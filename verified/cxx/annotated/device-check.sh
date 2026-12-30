#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The proved C++ under the device configuration (README, "The device
# configuration"). The C++ proofs are about renderings of the host build's
# Clang AST (LP64 and ILP32, env.sh's vm_cxx_flags). This compares, for
# every function a sidecar renders, the preprocessed tokens of its
# definition in the host 32-bit configuration with those of each device's
# firmware configuration (verified/tools/device_config.sh: the ESP-IDF
# compile command of the function's translation unit, device GCC, the
# generated sdkconfig.h), and the ABI facts the same tokens mean something
# by (abi-probe.cc: sizes, alignments, signedness, typedef identities),
# against the table device-differences.toml: every difference must be
# listed with its digest, and every listed one must still be there
# (verified/tools/device_render_check.toit). Then the Kconfig values of the
# model-checker jobs in the ESP32 configuration (../harness/esp32/sdkconfig.h)
# against the device configurations, and device-mc-check.sh: the
# configuration-sensitive model-checker families and renderings have a run
# in the device configuration or an entry of device-coverage.txt.
#
# Usage: device-check.sh [--self-test] [--targets "esp32 esp32c6 esp32s3"]
#                        [--table FILE] [--work DIR] [--report FILE]
#   --self-test  also checks that the check catches a conditional and a
#                device-only macro planted in a rendered function (copies
#                of src/ and of a sidecar), the device's mktime test back to
#                errno, and a stale table entry.
# Exit status: 0 when every difference is listed; 1 otherwise; 3 (a SKIP
# line) when ESP-IDF or a device compiler is missing.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
TARGETS="esp32 esp32c6 esp32s3"
# The struct layouts and the model-checker jobs are compared on the EC618 too.
LAYOUT_TARGETS="esp32 esp32s3 esp32c6 ec618"
TABLE="$ANNOTATED_DIR/device-differences.toml"
LAYOUT_TABLE="$ANNOTATED_DIR/device-layout.txt"
WORK="$ACXX_WORK/device-check"
MC_WORK="$ACXX_WORK/device-mc"
REPORT=""
SELF_TEST=0
LAYOUT_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --self-test) SELF_TEST=1 ;;
    --targets) shift; TARGETS="$1"; LAYOUT_TARGETS="$1" ;;
    --table) shift; TABLE="$1" ;;
    --layout-table) shift; LAYOUT_TABLE="$1" ;;
    --work) shift; WORK="$1" ;;
    --mc-work) shift; MC_WORK="$1" ;;
    --report) shift; REPORT="$1" ;;
    --layout-only) LAYOUT_ONLY=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
CLANG="${CLANGXX:-clang++}"
DEVICE_CONFIG="$REPO_ROOT/verified/tools/device_config.sh"
TOOL="$REPO_ROOT/verified/tools/device_render_check.toit"
mkdir -p "$WORK"

# The device compile commands (one configured build per target).
for t in $TARGETS; do
  out="$("$DEVICE_CONFIG" "$t")"
  case $? in
    0) ;;
    3) echo "$out"; exit 3 ;;
    *) echo "FAIL  device configuration of $t: $out"; exit 1 ;;
  esac
done
# A target of the layout probe only (the EC618) that is not installed is
# skipped with a SKIP line.
lt=""
for t in $LAYOUT_TARGETS; do
  [[ " $TARGETS " == *" $t "* ]] && { lt="$lt $t"; continue; }
  out="$("$DEVICE_CONFIG" "$t")"
  case $? in
    0) lt="$lt $t" ;;
    3) echo "SKIP  layouts on $t: $out" ;;
    *) echo "FAIL  device configuration of $t: $out"; exit 1 ;;
  esac
done
LAYOUT_TARGETS="${lt# }"

# pp_device TARGET ROOT UNIT OUT: preprocesses UNIT of the tree ROOT (the
# checkout or a mutant's copy) with TARGET's compile command. A unit the
# firmware does not compile (the host's OS layer, say) gets the command of
# src/objects.cc.
pp_device() {
  local target="$1" root="$2" unit="$3" out="$4" words=() args=() skip=0 w
  if ! mapfile -t words < <("$DEVICE_CONFIG" --command "$target" "$unit" 2> /dev/null) || [ ${#words[@]} -eq 0 ]; then
    mapfile -t words < <("$DEVICE_CONFIG" --command "$target" src/objects.cc) || return 1
  fi
  for w in "${words[@]:1}"; do
    if [ $skip = 1 ]; then skip=0; continue; fi
    case "$w" in
      -o|-c) skip=1; continue ;;
    esac
    # Paths of the checkout become the tree's (a mutant).
    args+=("${w//$REPO_ROOT\//$root/}")
  done
  (cd "$root" && "${words[0]}" "${args[@]}" -E "$unit" -o "$out")
}
pp_host() {
  local root="$1" unit="$2" out="$3"
  vm_cxx_flags "$root"
  (cd "$root" && "$CLANG" --target=i686-linux-gnu -E "${VM_CXX_FLAGS[@]}" "$unit" -o "$out")
}
# pp_clang_device TARGET ROOT UNIT OUT: as Clang preprocesses UNIT for a
# `@device TARGET` sidecar's rendering (env.sh's device_cxx_flags).
pp_clang_device() {
  local target="$1" root="$2" unit="$3" out="$4"
  device_cxx_flags "$root" "$target" "$unit" || return 1
  (cd "$root" && "$CLANG" -E "${DEVICE_CXX_FLAGS[@]}" "$unit" -o "$out")
}

# abi_facts NAME OUT: the facts of abi-probe.cc, "fact value" lines.
abi_facts() {
  local name="$1" out="$2" obj="$WORK/abi-$1.o" nm words=() args=() skip=0 w
  if [ "$name" = host ]; then
    vm_cxx_flags "$REPO_ROOT"
    "$CLANG" --target=i686-linux-gnu -c "${VM_CXX_FLAGS[@]}" "$ANNOTATED_DIR/abi-probe.cc" -o "$obj" || return 1
    nm=nm
  else
    mapfile -t words < <("$DEVICE_CONFIG" --command "$name" src/objects.cc) || return 1
    for w in "${words[@]:1}"; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      case "$w" in -o|-c) skip=1; continue ;; */src/objects.cc) continue ;; esac
      args+=("$w")
    done
    # (The EC618's CMake commands find the VM's headers next to the unit.)
    "${words[0]}" "${args[@]}" "-I$REPO_ROOT/src" -c "$ANNOTATED_DIR/abi-probe.cc" -o "$obj" || return 1
    nm="${words[0]%g++}nm"
  fi
  "$nm" -S "$obj" | awk '$4 ~ /^toit_abi_/ { n = $4; sub(/^toit_abi_/, "", n); printf "%s %d\n", n, strtonum("0x" $2) - 1 }' \
    | sort > "$out"
}

# check ROOT ANNOTATED TABLE DIR: preprocesses every unit for the host and
# each target into DIR and compares; prints the tool's output.
check() {
  local root="$1" annotated="$2" table="$3" dir="$4" t unit pids=() status=0
  mkdir -p "$dir/host"
  (cd "$annotated" && ls */*.render | grep -v '^tests/') > "$dir/sidecars"
  mapfile -t units < <(acxx_toit run "$TOOL" -- --repo "$root" --annotated "$annotated" --work "$dir" --list-units)
  [ ${#units[@]} -gt 0 ] || { echo "FAIL  no translation units"; return 1; }
  local -A started=()
  for unit in "${units[@]}"; do
    if [[ "$unit" == *" "* ]]; then
      # A `@device TARGET` sidecar's unit: Clang in that configuration and
      # the device GCC, on TARGET only (and only when it is checked).
      t="${unit%% *}" unit="${unit#* }"
      [[ " $TARGETS " == *" $t "* ]] || continue
      mkdir -p "$dir/clang-$t" "$dir/$t"
      pp_clang_device "$t" "$root" "$unit" "$dir/clang-$t/${unit//\//_}.i" > "$dir/clang-$t/${unit//\//_}.log" 2>&1 &
      pids+=($!)
      if [ -z "${started[$t/$unit]:-}" ]; then
        started[$t/$unit]=1
        pp_device "$t" "$root" "$unit" "$dir/$t/${unit//\//_}.i" > "$dir/$t/${unit//\//_}.log" 2>&1 &
        pids+=($!)
      fi
      continue
    fi
    pp_host "$root" "$unit" "$dir/host/${unit//\//_}.i" > "$dir/host/${unit//\//_}.log" 2>&1 &
    pids+=($!)
    for t in $TARGETS; do
      mkdir -p "$dir/$t"
      [ -n "${started[$t/$unit]:-}" ] && continue
      started[$t/$unit]=1
      pp_device "$t" "$root" "$unit" "$dir/$t/${unit//\//_}.i" > "$dir/$t/${unit//\//_}.log" 2>&1 &
      pids+=($!)
    done
  done
  for p in "${pids[@]}"; do wait "$p" || status=1; done
  if [ $status -ne 0 ]; then
    echo "FAIL  preprocessing (logs in $dir/*/*.log):"
    grep -l -E 'error' "$dir"/*/*.log | awk 'NR <= 5' | while read -r l; do echo "  $l"; grep -m3 error "$l"; done
    return 1
  fi
  # (Directories, not one argument per file: the VM does not start a
  # program with more than about eight arguments longer than 128 bytes.)
  acxx_toit run "$TOOL" -- --repo "$root" --annotated "$annotated" --work "$dir" --facts "$WORK" \
    --targets "${TARGETS// /,}" --table "$table" ${REPORT:+--report "$REPORT"} 2>&1
}

# constants TARGET: the renderings' constant checks (*.gen.constants.cc,
# *.abi.cc: each constant a proof uses, with the value it was proved with,
# as constants-check.sh compiles them for x86_64 and i686) compiled with
# TARGET's compile command; writes the failed assertions, "FILE<TAB>MESSAGE"
# lines, to $WORK/constants-TARGET.txt. Any other compile error fails.
constants() {
  local target="$1" words=() args=() skip=0 w f pids=() status=0 dir="$WORK/constants-$1"
  mkdir -p "$dir"
  mapfile -t words < <("$DEVICE_CONFIG" --command "$target" src/objects.cc) || return 1
  for w in "${words[@]:1}"; do
    if [ $skip = 1 ]; then skip=0; continue; fi
    case "$w" in -o|-c) skip=1; continue ;; */src/objects.cc) continue ;; esac
    args+=("$w")
  done
  for f in $(cd "$ANNOTATED_DIR" && ls */*.gen.constants.cc */*.abi.cc); do
    # The per-file defines utils.cc gets (env.sh's vm_cxx_flags has them too).
    (cd "$ANNOTATED_DIR" && "${words[0]}" "${args[@]}" -fsyntax-only -fno-access-control -fmax-errors=0 \
       -fdiagnostics-color=never -DTOIT_MODEL='"render"' -DVM_GIT_INFO='"render"' -DVM_GIT_VERSION='"render"' "$f") \
      > "$dir/${f//\//_}.log" 2>&1 &
    pids+=($!)
  done
  # The devices' values of device-constants.txt (run.sh's device_entries
  # proves with them), as static assertions in namespace toit; a type as
  # the identity of the C library's type with the one given.
  {
    echo '#include <top.h>'
    echo '#include <objects.h>'
    echo '#include <ctime>'
    echo '#include <type_traits>'
    echo 'namespace toit {'
    grep -v -E '^(#|ghost |type |$)' "$ANNOTATED_DIR/device-constants.txt" | while read -r name value; do
      echo "static_assert(($name) == ($value), \"device-constants.txt: $name\");"
    done
    grep -E '^type ' "$ANNOTATED_DIR/device-constants.txt" | while read -r _ name _ type; do
      echo "static_assert(std::is_same<::$name, $type>::value, \"device-constants.txt: type $name\");"
    done
    echo '}'
  } > "$dir/device-constants.cc"
  if ! "${words[0]}" "${args[@]}" -fsyntax-only -fno-access-control -fdiagnostics-color=never "$dir/device-constants.cc" \
      > "$dir/device-constants.log" 2>&1; then
    echo "FAIL  device-constants.txt does not hold on $target:"
    grep 'error:' "$dir/device-constants.log" | awk 'NR <= 5'
    status=1
  fi
  for w in "${pids[@]}"; do wait "$w"; done
  : > "$WORK/constants-$target.txt"
  for f in $(cd "$ANNOTATED_DIR" && ls */*.gen.constants.cc */*.abi.cc); do
    local log="$dir/${f//\//_}.log"
    sed -n 's/.*error: static assertion failed: \(.*\)$/\1/p' "$log" | sort -u | while IFS= read -r m; do
      printf '%s\t%s\n' "$f" "$m"
    done >> "$WORK/constants-$target.txt"
    if [ "$(grep 'error:' "$log" | grep -cv 'static assertion failed')" -gt 0 ]; then
      echo "FAIL  $f does not compile for $target (not a failed assertion; $log):"
      grep 'error:' "$log" | grep -v 'static assertion failed' | awk 'NR <= 3'
      status=1
    fi
  done
  return $status
}

# --- The struct layouts (README, "The device ABI"). --------------------------------
# The proofs' 32-bit configuration lays out the VM's structs as i686 does
# (Clang's sizeof, offsetof and alignof in VeriFast's ILP32 renderings and
# the ESBMC jobs' --32), the devices otherwise (int64, uint64 and double
# 8-aligned in structs; and the firmware's declarations). layouts measures,
# for every struct type the 32-bit model-checker jobs' code uses
# (device-mc-check.sh, used-types.txt) and every record listed `probe` in
# the table, its sizeof, alignof and each member's offset, in:
#   host   Clang i686 with the hosts' flags (the proofs' 32-bit model);
#   abi    the same with -malign-double -funsigned-char and 4 KB pages (the
#          ILP32-abi jobs, run.sh DEVICE_ABI_FLAGS);
#   TARGET each device's compile command (device GCC, firmware flags);
# by compiling a generated unit (layout-probe.h's headers; each value the
# size of a zero-filled array, read with nm; a line that does not compile
# for a configuration, a member or type it lacks, is absent there) and
# compares, against device-layout.txt:
#   RECORD abi REASON              host and abi differ (the int64/double
#                                  alignment): how the proofs cover it;
#   RECORD config TARGETS REASON   abi and a device differ (a declaration
#                                  the firmware compiles otherwise, or an ABI
#                                  difference -malign-double does not model);
#   RECORD probe REASON            measured although no job's code uses it;
#   RECORD unprobed REASON         a type with an abi difference that the
#                                  probe cannot name (declared in a .cc file);
#   fact NAME TARGETS REASON       an abi-probe.cc fact in which the abi
#                                  configuration and a device differ.
# An unlisted difference fails, and so does a listed one that is gone.
# Writes WORK/layout/report.tsv (every value of every configuration).
layout_compile() {
  # layout_compile NAME OBJ COMPILER ARGS...: compiles $dir/probe.cc (or
  # LAYOUT_SRC) into OBJ, dropping the lines it reports errors on (up to
  # five rounds).
  local name="$1" obj="$2" round src="$dir/probe-$1.cc" lines
  shift 2
  cp "${LAYOUT_SRC:-$dir/probe.cc}" "$src"
  for round in 1 2 3 4 5; do
    if "$@" -c -w -fno-access-control -fdiagnostics-color=never "$src" -o "$obj" > "$dir/compile-$name.log" 2>&1; then
      return 0
    fi
    lines=$(sed -n "s|^${src}:\([0-9]*\):[0-9]*: \(fatal \)\{0,1\}error:.*|\1|p" "$dir/compile-$name.log" | sort -un | tr '\n' ' ')
    [ -n "$lines" ] || return 1
    awk -v drop=" $lines" 'BEGIN { n = split(drop, d, " "); for (i = 1; i <= n; i++) D[d[i]] = 1 }
                          (FNR in D) && /^(L\(|typedef )/ { print "// absent: " $0; next } { print }' "$src" > "$src.new" && mv "$src.new" "$src"
  done
  return 1
}
# render_dims TABLE: the rendered functions (VeriFast) in the devices' ABI.
# VeriFast's 32-bit model knows neither the devices' struct layout nor
# their char: (1) no rendering may use the layout of a struct (sizeof or
# offsetof of one, its padding, a struct taken apart into bytes); (2) each
# rendered function's translation unit compiles to LLVM IR (i686, the hosts'
# flags, -O0, every inline function emitted) as it is, with -funsigned-char
# (char) and with -malign-double (abi), and a rendered function whose
# definition differs (alignment hints, dereferenceable sizes and struct
# field indices aside, as device-mc-check.sh) is listed in TABLE:
#   render FUNCTION char|abi REASON
# (FUNCTION: the sidecar's qualified name). A rendering of a device
# configuration (`@device`) is compiled for its target, not here.
render_dims() {
  local table="$1" dir="$WORK/layout/render" u n f status=0
  mkdir -p "$dir"
  local uses
  uses=$(cd "$ANNOTATED_DIR" && ls */*.gen.c */*.gen.h */*.c */*.gh model/*.h 2> /dev/null | grep -v '^tests/' |
         xargs grep -nE 'sizeof *\( *(struct +)?[A-Z][A-Za-z_0-9]* *\)|offsetof *\(|_padding\b|close_struct|open_struct' 2> /dev/null)
  if [ -n "$uses" ]; then
    echo "FAIL  layouts: a rendering uses the layout of a struct (VeriFast's 32-bit model is i686's, not the devices'):"
    printf '%s\n' "$uses" | awk 'NR <= 5 { print "  " $0 }'
    status=1
  fi
  (cd "$ANNOTATED_DIR" && for s in $(ls */*.render | grep -v '^tests/'); do
     grep -q '^@device ' "$s" && continue
     awk '/^@render / { tu = $2; for (i = 4; i <= NF; i++) if ($i ~ /^tu=/) tu = substr($i, 4); print tu "\t" $3 }' "$s"
   done) | sort -u > "$dir/rendered.tsv"
  vm_cxx_flags "$REPO_ROOT"
  local ir=(-S -emit-llvm -O0 -w -Xclang -disable-llvm-passes -Xclang -femit-all-decls)
  local pids=()
  for u in $(cut -f1 "$dir/rendered.tsv" | sort -u); do
    for n in base:-DTOIT_DEVICE_ABI_BASE char:-funsigned-char abi:-malign-double; do
      (cd "$REPO_ROOT" && "$CLANG" --target=i686-linux-gnu "${VM_CXX_FLAGS[@]}" "${n#*:}" "${ir[@]}" "$u" -o "$dir/${u//\//_}.${n%%:*}.ll") \
        2> "$dir/${u//\//_}.${n%%:*}.log" &
      pids+=($!)
      while [ "$(jobs -rp | wc -l)" -ge "${DEVICE_CHECK_JOBS:-8}" ]; do sleep 0.2; done
    done
  done
  for f in "${pids[@]}"; do wait "$f" || status=1; done
  [ $status = 0 ] || { echo "FAIL  layouts: a rendered unit does not compile to IR ($dir/*.log)"; return 1; }
  # Each definition: NAME, then a digest of its normalized text.
  local norm='
    function noalign(line,   pre) {
      gsub(/,? align [0-9]+/, "", line); gsub(/ dereferenceable(_or_null)?\([0-9]+\)/, "", line)
      gsub(/, !dbg ![0-9]+/, "", line); gsub(/ !dbg ![0-9]+/, "", line); gsub(/, ![a-z_.]+ ![0-9]+/, "", line); gsub(/ #[0-9]+/, "", line)
      if (match(line, /getelementptr( (inbounds|nuw|nusw|inrange\([^)]*\)))* \(?%("[^"]+"|[-A-Za-z$._0-9]+), /)) {
        pre = substr(line, 1, RSTART + RLENGTH - 1); line = substr(line, RSTART + RLENGTH)
        gsub(/i(8|16|32|64) -?[0-9]+/, "i# #", line); line = pre line
      }
      return line
    }
    function digest(s,   h, i, n) {
      h = 0; n = length(s)
      for (i = 1; i <= n; i++) h = (h * 131 + ord[substr(s, i, 1)]) % 2147483629
      return n ":" h
    }
    BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
    /^define / { match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(/, m); cur = m[1]; gsub(/"/, "", cur); body = noalign($0); infn = 1; next }
    infn { if ($0 ~ /^ *#dbg_/) next; body = body "\n" noalign($0); if ($0 ~ /^}/) { infn = 0; print cur "\t" digest(body) } ; next }'
  for f in "$dir"/*.base.ll; do
    local tag="${f%.base.ll}"
    for n in base char abi; do
      LC_ALL=C awk "$norm" "$tag.$n.ll" | sort > "$tag.$n.digest" &
    done
    wait
    cut -f1 "$tag.base.digest" | c++filt | paste - <(cut -f1 "$tag.base.digest") > "$tag.names"
  done
  # The rendered functions' definitions (a C++ name matches the demangled
  # name before its parameters or template arguments; an extern "C" one
  # itself), compared; the entries of TABLE.
  awk -F'\t' -v dir="$dir" -v table="$table" '
    BEGIN {
      while ((getline l < table) > 0) {
        if (l ~ /^[ \t]*(#|$)/) continue
        split(l, w, /[ \t]+/)
        if (w[1] == "render") { E[w[2], w[3]] = l; used[w[2], w[3]] = 0 }
      }
    }
    function load(tag,   l, a, n) {
      if (tag in loaded) return; loaded[tag] = 1
      while ((getline l < (dir "/" tag ".names")) > 0) { split(l, a, "\t"); dem[tag, ++nn[tag]] = a[1]; man[tag, nn[tag]] = a[2] }
      for (n = 1; n <= 3; n++) {
        d = (n == 1) ? "base" : (n == 2) ? "char" : "abi"
        while ((getline l < (dir "/" tag "." d ".digest")) > 0) { split(l, a, "\t"); D[tag, d, a[1]] = a[2] }
      }
    }
    {
      u = $1; q = $2; tag = u; gsub(/\//, "_", tag); load(tag); found = 0
      for (i = 1; i <= nn[tag]; i++) {
        x = dem[tag, i]
        if (!(x == q || index(x, q "(") == 1 || index(x, q "<") == 1 || index(x, " " q "(") > 0 || index(x, " " q "<") > 0)) continue
        found++; m = man[tag, i]
        for (k = 1; k <= 2; k++) {
          dim = (k == 1) ? "char" : "abi"
          if (D[tag, "base", m] == D[tag, dim, m]) continue
          if ((q, dim) in E) { used[q, dim] = 1; continue }
          print "FAIL  layouts: the rendered " q " (" u ") compiles otherwise with the devices'"'"' " (dim == "char" ? "unsigned char" : "64-bit alignment") " and device-layout.txt has no render entry (" dim ")"; failures++
        }
      }
      if (!found) { missing[q] = u }
      checked++
    }
    END {
      for (q in missing) print "note  layouts: the rendered " q " (" missing[q] ") is not emitted in its unit; not compared"
      for (k in used) if (!used[k]) { split(k, p, SUBSEP); print "FAIL  device-layout.txt: stale render entry: " E[p[1], p[2]]; failures++ }
      printf "layouts: %d rendered functions compared with unsigned char and 8-aligned 64-bit members\n", checked
      exit failures > 0
    }' "$dir/rendered.tsv" || status=1
  return $status
}
layout_values() {
  # layout_values OBJ NM OUT: the values, "N value" lines.
  "$2" -S "$1" | awk '$4 ~ /^toit_layout_[0-9]+$/ { n = $4; sub(/^toit_layout_/, "", n); printf "%s %d\n", n, strtonum("0x" $2) - 1 }' | sort -n > "$3"
}
# layout_map DUMP WANTED BITS: the records of Clang's record-layout dump
# DUMP that WANTED names (a record's name without template arguments, the
# anonymous namespace left out: the probe names such a type from inside its
# unit), as "FIELD<TAB>RECORD" lines (sizeof, alignof, each direct data
# member); bit-fields to BITS. A record without a name of its own (typedef
# struct { ... } NAME;) is named by its typedef, read from its source; an
# empty class has its sizeof and alignof.
layout_map() {
  awk -v wanted="$2" -v bits="$3" '
    function norm(s) { gsub(/\(anonymous namespace\)::/, "", s); return s }
    # The typedef name of the unnamed record at FILE:LINE: the first "} NAME;"
    # line from there.
    function typedef_name(file, line,   l, i, name, mm) {
      name = ""; i = 0
      while ((getline l < file) > 0) {
        if (++i < line) continue
        if (match(l, /^[ \t]*\}[ \t]*([A-Za-z_][A-Za-z_0-9]*)[ \t]*;/, mm)) { name = mm[1]; break }
      }
      close(file)
      return (name in TAIL) ? TAIL[name] : ""
    }
    BEGIN { while ((getline w < wanted) > 0) { w = norm(w); W[w] = 1; t = w; sub(/^.*::/, "", t); TAIL[t] = w } }
    /\*\*\* Dumping AST Record Layout/ { rec = ""; next }
    rec == "" && match($0, /^ +0 \| (class|struct|union) (.*)$/, m) {
      r = m[2]; sub(/ \(empty\)$/, "", r)
      if (match(r, /^([A-Za-z_0-9:]*::)?\(unnamed at (.*):([0-9]+):[0-9]+\)$/, um)) { r = typedef_name(um[2], um[3]); if (r == "") { rec = "-"; next } }
      r = norm(r); base = r; gsub(/<.*$/, "", base)
      if (!(base in W) || r ~ /\(anonymous|\(unnamed|lambda/ || (r in seen)) { rec = "-"; next }
      rec = r; seen[r] = 1; order[++n] = r; next }
    # A bit-field (offset BYTE:FIRST-LAST): its layout is not measured.
    rec != "" && rec != "-" && /^ +[0-9]+:[0-9]+-[0-9]+ \|   [^ ]/ { print rec "\t" $0 > bits; next }
    rec != "" && rec != "-" && match($0, /^ +[0-9]+ \|   ([^ ].*[^ ])$/, m) {
      d = m[1]
      if (d ~ /\((base|primary base|virtual base|vtable pointer|vbtable pointer|empty)\)$/) next
      k = split(d, parts, " "); f = parts[k]
      if (f ~ /^[A-Za-z_][A-Za-z_0-9]*$/) fields[rec] = fields[rec] " " f
      next }
    END {
      for (i = 1; i <= n; i++) {
        r = order[i]; print "sizeof\t" r; print "alignof\t" r
        k = split(fields[r], fs, " "); for (j = 1; j <= k; j++) print fs[j] "\t" r
      }
    }' "$1"
}
layouts() {
  local table="$1" used="$2" abi_types="$3" root="${4:-$REPO_ROOT}" dir="${5:-$WORK/layout}" t status=0
  rm -rf "$dir"
  mkdir -p "$dir"
  vm_cxx_flags "$root"
  local host=("$CLANG" --target=i686-linux-gnu "${VM_CXX_FLAGS[@]}")
  printf '#include "%s"\n' "$ANNOTATED_DIR/layout-probe.h" > "$dir/records.cc"
  "${host[@]}" -fsyntax-only -w -Xclang -fdump-record-layouts-complete "$dir/records.cc" > "$dir/dump.txt" 2> "$dir/dump.log" \
    || { echo "FAIL  layouts: layout-probe.h does not compile for the host (i686; $dir/dump.log)"; return 1; }
  # The records: the used types and the table's `probe` lines (template
  # instances: every instance the headers declare).
  { cat "$used"; awk '$2 == "probe" { print $1 }' "$table"; } | sort -u > "$dir/wanted.txt"
  # The dump's records (outermost lines) and their direct members: "INDEX
  # RECORD FIELD UNIT" lines, FIELD sizeof, alignof or the member's name,
  # UNIT 0 for layout-probe.h's records.
  : > "$dir/bit-fields.txt"
  layout_map "$dir/dump.txt" "$dir/wanted.txt" "$dir/bit-fields.txt" | awk -F'\t' '{ print NR "\t" $2 "\t" $1 "\t0" }' > "$dir/map.tsv"
  # The records declared in a .cc file or in a header layout-probe.h does not
  # include (device-layout.txt `unit` entries): each FILE is a unit of its
  # own (the probe includes it, as the harnesses include the .cc files),
  # measured as the records above in every configuration. Units: FILE per
  # line, numbered from 1.
  awk '$2 == "unit" { print $3 }' "$table" | sort -u > "$dir/units.txt"
  local unit k=0
  while read -r unit; do
    k=$((k + 1))
    awk -v f="$unit" '$2 == "unit" && $3 == f { print $1 }' "$table" > "$dir/wanted-u$k.txt"
    printf '#include "%s"\n' "$root/$unit" > "$dir/records-u$k.cc"
    if ! "${host[@]}" -fsyntax-only -w -fno-access-control -Xclang -fdump-record-layouts-complete "$dir/records-u$k.cc" \
        > "$dir/dump-u$k.txt" 2> "$dir/dump-u$k.log"; then
      echo "FAIL  layouts: the unit $unit does not compile for the host (i686; $dir/dump-u$k.log)"
      status=1
      continue
    fi
    layout_map "$dir/dump-u$k.txt" "$dir/wanted-u$k.txt" "$dir/bit-fields.txt" |
      awk -F'\t' -v b="$(wc -l < "$dir/map.tsv")" -v u="$k" '{ print b + NR "\t" $2 "\t" $1 "\t" u }' >> "$dir/map.tsv"
  done < "$dir/units.txt"
  if [ -s "$dir/bit-fields.txt" ]; then
    echo "FAIL  layouts: a measured record has a bit-field, whose layout the probe does not compare (offsetof cannot name it):"
    awk 'NR <= 5 { print "  " $0 }' "$dir/bit-fields.txt"
    status=1
  fi
  # The probe units: a typedef per record (a template argument list has
  # commas, offsetof is a macro), a line per value; probe.cc for
  # layout-probe.h's records, probe-uK.cc for unit K's.
  local u
  for u in $(seq 0 "$k"); do
    local src="$dir/probe.cc" include="$ANNOTATED_DIR/layout-probe.h"
    [ "$u" = 0 ] || { src="$dir/probe-u$u.cc"; include="$root/$(sed -n "${u}p" "$dir/units.txt")"; }
    {
      echo "// Generated by device-check.sh (layouts): do not edit."
      printf '#include "%s"\n' "$include"
      echo '#define L(n, v) extern "C" { char toit_layout_##n[(v) + 1]; }'
      awk -F'\t' -v u="$u" '$4 != u { next }
        !($2 in T) { T[$2] = ++n; print "typedef " $2 " toit_layout_t" n ";" }
        { t = "toit_layout_t" T[$2]
          if ($3 == "sizeof") print "L(" $1 ", sizeof(" t "))"
          else if ($3 == "alignof") print "L(" $1 ", alignof(" t "))"
          else print "L(" $1 ", offsetof(" t ", " $3 "))" }' "$dir/map.tsv"
    } > "$src"
  done
  # layout_config NAME NM COMPILER ARGS...: the values of every probe unit in
  # one configuration (values-NAME.txt). layout-probe.h's must compile; a
  # unit that does not (a .cc the configuration does not build) leaves its
  # records absent there.
  layout_config() {
    local name="$1" nm_tool="$2" uu
    shift 2
    LAYOUT_SRC="$dir/probe.cc" layout_compile "$name" "$dir/$name.o" "$@" || return 1
    layout_values "$dir/$name.o" "$nm_tool" "$dir/values-$name.txt"
    for uu in $(seq 1 "$k"); do
      if LAYOUT_SRC="$dir/probe-u$uu.cc" layout_compile "$name-u$uu" "$dir/$name-u$uu.o" "$@"; then
        layout_values "$dir/$name-u$uu.o" "$nm_tool" "$dir/values-$name-u$uu.txt"
        cat "$dir/values-$name-u$uu.txt" >> "$dir/values-$name.txt"
      else
        echo "note  layouts: the unit $(sed -n "${uu}p" "$dir/units.txt") does not compile in the $name configuration: its records are absent there"
      fi
    done
  }
  # The configurations. A typedef line that does not compile drops the
  # values of its record (absent).
  local configs="host abi"
  layout_config host nm "${host[@]}" || { echo "FAIL  layouts: the probe does not compile for the host ($dir/compile-host.log)"; return 1; }
  layout_config abi nm "${host[@]}" -malign-double -funsigned-char -DTOIT_HOST_SMALL_PAGES \
    || { echo "FAIL  layouts: the probe does not compile in the abi configuration ($dir/compile-abi.log)"; return 1; }
  for t in $LAYOUT_TARGETS; do
    local words=() args=() skip=0 w
    mapfile -t words < <("$DEVICE_CONFIG" --command "$t" src/objects.cc) || return 1
    for w in "${words[@]:1}"; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      case "$w" in -o|-c) skip=1; continue ;; */src/objects.cc|-fdiagnostics-color=*|-Werror*) continue ;; esac
      args+=("${w//$REPO_ROOT\//$root/}")
    done
    layout_config "$t" "${words[0]%g++}nm" "${words[0]}" "${args[@]}" "-I$root/src" \
      || { echo "FAIL  layouts: the probe does not compile for $t ($dir/compile-$t.log)"; status=1; continue; }
    configs="$configs $t"
  done
  # The scalar facts of abi-probe.cc in the abi configuration (the device
  # ones are abi_facts's).
  "${host[@]}" -malign-double -funsigned-char -c "$ANNOTATED_DIR/abi-probe.cc" -o "$dir/abi-facts.o" \
    || { echo "FAIL  layouts: abi-probe.cc does not compile in the abi configuration"; return 1; }
  nm -S "$dir/abi-facts.o" | awk '$4 ~ /^toit_abi_/ { n = $4; sub(/^toit_abi_/, "", n); printf "%s %d\n", n, strtonum("0x" $2) - 1 }' | sort > "$dir/facts-abi.txt"
  # The report and the verdicts.
  awk -v dir="$dir" -v configs="$configs" -v targets="$LAYOUT_TARGETS" -v table="$table" \
      -v used="$used" -v abitypes="$abi_types" '
    function listed(entry_targets, t) { return entry_targets == "*" || index("," entry_targets ",", "," t ",") > 0 }
    function norm(s) { gsub(/\(anonymous namespace\)::/, "", s); return s }
    BEGIN {
      nc = split(configs, C, " "); nt = split(targets, TG, " ")
      while ((getline l < (dir "/map.tsv")) > 0) { split(l, a, "\t"); rec[a[1]] = a[2]; fld[a[1]] = a[3]; N = a[1]; R[a[2]] = 1; if (a[4] == 0) MAIN[a[2]] = 1 }
      for (i = 1; i <= nc; i++) {
        f = dir "/values-" C[i] ".txt"
        while ((getline l < f) > 0) { split(l, a, " "); V[C[i], a[1]] = a[2] }
      }
      while ((getline l < used) > 0) U[norm(l)] = 1
      while ((getline l < abitypes) > 0) A[l] = 1
      while ((getline l < table) > 0) {
        if (l ~ /^[ \t]*(#|$)/) continue
        n = split(l, w, /[ \t]+/)
        if (w[2] == "abi") { E_abi[w[1]] = l }
        else if (w[2] == "config") { E_cfg[w[1]] = w[3]; E_cfg_line[w[1]] = l }
        else if (w[2] == "probe") { E_probe[w[1]] = l }
        else if (w[2] == "unprobed") { E_unprobed[w[1]] = l }
        else if (w[2] == "unit") { E_unit[w[1]] = l }
        else if (w[2] == "unmeasured") { E_unmeasured[w[1]] = l }
        else if (w[1] == "fact") { E_fact[w[2]] = w[3]; E_fact_line[w[2]] = l }
        else if (w[1] == "render") { }
        else { print "FAIL  device-layout.txt: not an entry: " l; failures++ }
      }
    }
    END {
      # The report.
      hdr = "n\trecord\tvalue"; for (i = 1; i <= nc; i++) hdr = hdr "\t" C[i]; print hdr > (dir "/report.tsv")
      for (k = 1; k <= N; k++) {
        line = k "\t" rec[k] "\t" fld[k]
        for (i = 1; i <= nc; i++) { v = ((C[i], k) in V) ? V[C[i], k] : "-"; line = line "\t" v }
        print line > (dir "/report.tsv")
        r = rec[k]; h = ((("host"), k) in V) ? V["host", k] : "-"; ab = (("abi", k) in V) ? V["abi", k] : "-"
        if (h != ab) { abi_diff[r] = abi_diff[r] " " fld[k] "(" h "/" ab ")" }
        for (j = 1; j <= nt; j++) {
          t = TG[j]
          dv = ((t, k) in V) ? V[t, k] : "-"
          if (dv != ab) { cfg_diff[r, t] = cfg_diff[r, t] " " fld[k] "(" ab "/" dv ")"; cfg_any[r] = 1 }
        }
      }
      records = 0; for (r in R) records++
      nabi = 0; ncfg = 0
      for (r in R) {
        if (r in abi_diff) {
          nabi++
          base = r; sub(/<.*$/, "", base)
          if (!(r in E_abi) && !(base in E_abi)) { print "FAIL  layouts: " r " is laid out otherwise with the devices'"'"' 64-bit alignment (host/abi:" abi_diff[r] ") and device-layout.txt has no abi entry"; failures++ }
          else { used_abi[(r in E_abi) ? r : base] = 1 }
        }
        for (j = 1; j <= nt; j++) {
          t = TG[j]
          if (!((r, t) in cfg_diff)) continue
          ncfg++
          base = r; sub(/<.*$/, "", base)
          e = (r in E_cfg) ? r : (base in E_cfg) ? base : ""
          if (e == "" || !listed(E_cfg[e], t)) { print "FAIL  layouts: " r " differs on " t " from the abi configuration (abi/" t ":" cfg_diff[r, t] ") and device-layout.txt has no config entry for " t; failures++ }
          else used_cfg[e, t] = 1
        }
      }
      # Stale entries.
      for (e in E_abi) if (!(e in used_abi)) { print "FAIL  device-layout.txt: stale abi entry (no difference): " E_abi[e]; failures++ }
      for (e in E_cfg) {
        n = split(E_cfg[e], et, ","); any = 0
        for (j = 1; j <= nt; j++) if ((e, TG[j]) in used_cfg) any = 1
        if (E_cfg[e] == "*") { if (!any) { print "FAIL  device-layout.txt: stale config entry (no difference): " E_cfg_line[e]; failures++ } ; continue }
        for (i = 1; i <= n; i++) {
          tt = et[i]; checked = 0; for (j = 1; j <= nt; j++) if (TG[j] == tt) checked = 1
          if (checked && !((e, tt) in used_cfg)) { print "FAIL  device-layout.txt: stale config entry (no difference on " tt "): " E_cfg_line[e]; failures++ }
        }
      }
      for (e in E_probe) {
        if (e in U) { print "FAIL  device-layout.txt: redundant probe entry (a job uses it): " E_probe[e]; failures++ }
        found = 0; for (r in R) { b = r; sub(/<.*$/, "", b); if (b == e) found = 1 }
        if (!found) { print "FAIL  device-layout.txt: probe entry not in layout-probe.h'"'"'s headers: " E_probe[e]; failures++ }
      }
      # The types with an abi difference (device-mc-check.sh) the probe does
      # not name.
      for (r in R) { b = r; sub(/<.*$/, "", b); probed[b] = 1 }
      nun = 0
      for (u in A) {
        if (u !~ /^(toit::|toit_v2_)/) continue
        if (u in probed) continue
        nun++
        if (!(u in E_unprobed)) { print "FAIL  layouts: " u " is laid out otherwise with the devices'"'"' alignment (device-mc-check.sh) and the probe does not measure it (layout-probe.h), no unprobed entry"; failures++ }
        else used_unprobed[u] = 1
      }
      for (e in E_unprobed) if (!(e in used_unprobed)) { print "FAIL  device-layout.txt: stale unprobed entry: " E_unprobed[e]; failures++ }
      # Every struct type a job uses is measured (layout-probe.h, or a unit
      # entry: a .cc file or another header) or listed unmeasured with why
      # no job depends on its layout.
      nunm = 0; nunit = 0
      for (u in U) {
        if (u in probed) {
          if (u in E_unmeasured) { print "FAIL  device-layout.txt: stale unmeasured entry (the probe measures it): " E_unmeasured[u]; failures++ }
          continue
        }
        if (u in E_unmeasured) { nunm++; used_unm[u] = 1; continue }
        print "FAIL  layouts: " u " is used by a model-checker job and the probe does not measure it (declared in a .cc file or a header layout-probe.h does not include: a unit entry) and device-layout.txt has no unmeasured entry"; failures++
      }
      for (e in E_unmeasured) if (!(e in used_unm) && !(e in probed)) { print "FAIL  device-layout.txt: stale unmeasured entry (no job uses it): " E_unmeasured[e]; failures++ }
      for (e in E_unit) {
        if (!(e in probed)) { print "FAIL  device-layout.txt: a unit entry whose file does not declare its record (not measured): " E_unit[e]; failures++ }
        else if (e in MAIN) { print "FAIL  device-layout.txt: a redundant unit entry (layout-probe.h declares the record): " E_unit[e]; failures++ }
        else if (!(e in U)) { print "FAIL  device-layout.txt: a unit entry for a type no job uses: " E_unit[e]; failures++ }
        else nunit++
      }
      printf "layouts: %d used struct types measured in their units (.cc files, other headers), %d listed unmeasured\n", nunit, nunm
      printf "layouts: %d records (%d values) on %s; %d with the devices'"'"' 64-bit alignment, %d record/target differences from the abi configuration\n", records, N, configs, nabi, ncfg
      exit failures > 0
    }' || status=1
  # (Not for a copy of the tree: the self-test plants declarations only.)
  [ "$root" = "$REPO_ROOT" ] && { render_dims "$table" || status=1; }
  # The scalar facts: the abi configuration against each device.
  local f t2 v vd ok=1
  while read -r f v; do
    for t2 in $LAYOUT_TARGETS; do
      vd=$(awk -v f="$f" '$1 == f { print $2 }' "$WORK/abi-$t2.txt")
      local entry
      entry=$(awk -v f="$f" '$1 == "fact" && $2 == f { print $3 }' "$table")
      if [ "$vd" != "$v" ]; then
        if [[ ",$entry," != *",$t2,"* ]]; then
          echo "FAIL  layouts: the ABI fact $f is $v in the abi configuration, $vd on $t2, and device-layout.txt has no fact entry for $t2"
          status=1; ok=0
        fi
      elif [[ ",$entry," == *",$t2,"* ]]; then
        echo "FAIL  device-layout.txt: stale fact entry ($f is the same on $t2)"
        status=1; ok=0
      fi
    done
  done < "$dir/facts-abi.txt"
  [ $ok = 1 ] && echo "layouts: the abi configuration's ABI facts are each device's, less the listed ones"
  [ $status = 0 ] && echo "ok    layouts: every struct layout difference between the proofs' 32-bit model, the ILP32-abi model and the devices is listed"
  return $status
}

# layout_selftests: the layout comparison must report a difference it is not
# told about (an entry removed: a 64-bit alignment difference, a device's
# declaration, a rendered function's char use), a stale entry, and a
# member planted in a copy of the tree (an int64 in a struct: a 64-bit
# alignment difference; a member under TOIT_FREERTOS: a device declaration).
# Prints its verdicts; returns the number of failures.
layout_selftests() {
  local failures=0 m="$WORK/self-test-layouts" out
  rm -rf "$m"
  mkdir -p "$m"
  lst() {
    local label="$1" table="$2" expect="$3" root="${4:-$REPO_ROOT}"
    out="$(layouts "$table" "$MC_WORK/used-types.txt" "$MC_WORK/abi-types.txt" "$root" "$m/$label" 2>&1)"
    if [ $? -ne 0 ] && grep -qE "$expect" <<< "$out"; then
      echo "self-test ok    layouts-$label: $(grep -m1 -E "$expect" <<< "$out" | cut -c1-160)"
    else
      echo "self-test FAIL  layouts-$label: not reported (expected /$expect/):"
      printf '%s\n' "$out" | grep -E '^FAIL' | awk 'NR <= 5'
      failures=$((failures + 1))
    fi
  }
  grep -v '^toit::PolicyQuotas abi ' "$LAYOUT_TABLE" > "$m/no-abi.txt"
  lst no-abi-entry "$m/no-abi.txt" "toit::PolicyQuotas is laid out otherwise with the devices' 64-bit alignment"
  grep -v '^toit::Mutex config ' "$LAYOUT_TABLE" > "$m/no-config.txt"
  lst no-config-entry "$m/no-config.txt" "toit::Mutex differs on [a-z0-9]+ from the abi configuration"
  grep -v '^render toit::format_fixed_double char ' "$LAYOUT_TABLE" > "$m/no-render.txt"
  lst no-render-entry "$m/no-render.txt" "the rendered toit::format_fixed_double .* unsigned char"
  { cat "$LAYOUT_TABLE"; echo "toit::Chunk config esp32 self-test"; } > "$m/stale.txt"
  lst stale-entry "$m/stale.txt" "stale config entry .*toit::Chunk"
  # The planted members (a copy of src/ with os_page_extent.h changed:
  # OSPageExtent, which no entry lists, gets an int64 after a 4-byte member
  # and a member only the devices compile).
  local tree="$m/tree" d
  mkdir -p "$tree"
  for d in $(ls -A "$REPO_ROOT"); do
    [ "$d" = src ] || [ "$d" = .git ] || ln -s "$REPO_ROOT/$d" "$tree/$d"
  done
  cp -rs "$REPO_ROOT/src" "$tree/src"
  rm "$tree/src/os_page_extent.h"
  FROM=$'struct OSPageExtent {\n' TO=$'struct OSPageExtent {\n#ifdef TOIT_FREERTOS\n  uint8 planted_device_member;\n#endif\n  uint32 planted_before;\n  int64 planted_wide;\n' \
    perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' "$REPO_ROOT/src/os_page_extent.h" > "$tree/src/os_page_extent.h" \
    || { echo "self-test FAIL  layouts-planted: struct OSPageExtent is not found once in src/os_page_extent.h"; return $((failures + 1)); }
  lst planted-alignment "$LAYOUT_TABLE" "toit::OSPageExtent is laid out otherwise with the devices' 64-bit alignment .*planted_wide" "$tree"
  # (A member the host lacks is not measured itself; it moves the others.)
  lst planted-declaration "$LAYOUT_TABLE" "toit::OSPageExtent differs on [a-z0-9]+ from the abi configuration .*planted_before\\(0/4\\)" "$tree"
  # The used types outside layout-probe.h (branch proofs/audit-leftovers): a
  # unit entry or an unmeasured entry removed, a stale unmeasured entry, and
  # an int64 planted in a record of a .cc file (NestingTracker, messaging.cc:
  # measured by its unit, so its alignment difference is found).
  grep -v '^toit::NestingTracker unit ' "$LAYOUT_TABLE" > "$m/no-unit.txt"
  lst no-unit-entry "$m/no-unit.txt" "toit::NestingTracker is used by a model-checker job and the probe does not measure it"
  grep -v '^toit::SpawnThread unmeasured ' "$LAYOUT_TABLE" > "$m/no-unmeasured.txt"
  lst no-unmeasured-entry "$m/no-unmeasured.txt" "toit::SpawnThread is used by a model-checker job and the probe does not measure it"
  { cat "$LAYOUT_TABLE"; echo "toit::Chunk unmeasured self-test"; } > "$m/stale-unmeasured.txt"
  lst stale-unmeasured "$m/stale-unmeasured.txt" "stale unmeasured entry .*toit::Chunk"
  rm "$tree/src/messaging.cc"
  FROM=$'  int* nesting_;\n};' TO=$'  int* nesting_;\n  int64 planted_wide;\n};' \
    perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' "$REPO_ROOT/src/messaging.cc" > "$tree/src/messaging.cc" \
    || { echo "self-test FAIL  layouts-planted-unit: NestingTracker's member is not found once in src/messaging.cc"; return $((failures + 1)); }
  lst planted-unit "$LAYOUT_TABLE" "toit::NestingTracker is laid out otherwise with the devices' 64-bit alignment .*sizeof" "$tree"
  return $failures
}

if [ $LAYOUT_ONLY = 1 ]; then
  for t in $LAYOUT_TARGETS; do
    abi_facts "$t" "$WORK/abi-$t.txt" || { echo "FAIL  the ABI probe does not compile for $t"; exit 1; }
  done
  layouts "$LAYOUT_TABLE" "$MC_WORK/used-types.txt" "$MC_WORK/abi-types.txt"
  status=$?
  [ $SELF_TEST = 1 ] || exit $status
  layout_selftests || { echo "FAIL  device layout self-test"; exit 1; }
  exit $status
fi

start=$(date +%s)
abi_facts host "$WORK/abi-host.txt" || { echo "FAIL  the ABI probe does not compile for the host"; exit 1; }
for t in $TARGETS; do
  abi_facts "$t" "$WORK/abi-$t.txt" || { echo "FAIL  the ABI probe does not compile for $t"; exit 1; }
  constants "$t" || exit 1
done
check "$REPO_ROOT" "$ANNOTATED_DIR" "$TABLE" "$WORK/checkout"
status=$?

# The firmware configuration of the model-checker jobs in the ESP32
# configuration (../harness/esp32/sdkconfig.h): each value is the classic
# ESP32's, each name listed undefined is undefined there, and each symbolic
# setting's range holds every device configuration's value.
sdkconfig_check() {
  local stub="$ANNOTATED_DIR/../harness/esp32/sdkconfig.h" t cfg name value lo hi actual failures=0
  for t in $TARGETS; do
    cfg="$("$DEVICE_CONFIG" "$t")/config/sdkconfig.h"
    [ -f "$cfg" ] || { echo "FAIL  no generated sdkconfig.h for $t ($cfg)"; failures=$((failures + 1)); continue; }
    while read -r name lo hi; do
      actual=$(awk -v n="$name" '$1 == "#define" && $2 == n { print $3 }' "$cfg")
      if [ -z "$actual" ] || [ "$actual" -lt "$lo" ] || [ "$actual" -gt "$hi" ]; then
        echo "FAIL  esp32/sdkconfig.h: $name is ${actual:-undefined} on $t, outside the range [$lo, $hi] the jobs assume"
        failures=$((failures + 1))
      fi
    done < <(sed -n 's|^// device-check.sh: range \([A-Z0-9_]*\) \([0-9]*\) \([0-9]*\)$|\1 \2 \3|p' "$stub")
    [ "$t" = esp32 ] || continue
    while read -r name value; do
      actual=$(awk -v n="$name" '$1 == "#define" && $2 == n { print $3 }' "$cfg")
      [ "$actual" = "$value" ] || { echo "FAIL  esp32/sdkconfig.h: $name is $value, the esp32 configuration has ${actual:-undefined}"; failures=$((failures + 1)); }
    done < <(awk '$1 == "#define" && $2 ~ /^CONFIG_/ && $3 !~ /^cxxv_/ { print $2, $3 }' "$stub")
    while read -r name; do
      grep -qE "^#define $name( |$)" "$cfg" && { echo "FAIL  esp32/sdkconfig.h: $name is listed undefined, the esp32 configuration defines it"; failures=$((failures + 1)); }
    done < <(sed -n 's|^// device-check.sh: undefined \([A-Z0-9_]*\)$|\1|p' "$stub")
  done
  [ $failures = 0 ] && echo "ok    esp32/sdkconfig.h: the ESP32 jobs' Kconfig values are the firmware's"
  return $failures
}
sdkconfig_check || status=1
# The model-checker jobs and the renderings under the device configuration
# (device-mc-check.sh: the configuration-sensitive families need a device run
# or an entry of device-coverage.txt). It lists the jobs (run.sh --list) and
# compiles their inputs afterwards, so with a work directory of its own,
# MC_WORK/work: the inputs of a listing in ACXX_WORK/list are removed when
# another check of the gate lists anew (mc-callee-check.sh, mutation-check.sh).
mc_args=()
[ $SELF_TEST = 1 ] && mc_args+=(--self-test)
mkdir -p "$MC_WORK/work"
ACXX_WORK="$(cd "$MC_WORK/work" && pwd)" "$ANNOTATED_DIR/device-mc-check.sh" --targets "$LAYOUT_TARGETS" --work "$MC_WORK" "${mc_args[@]}" || status=1
# The struct layouts of the code those jobs use, the abi facts and the
# rendered functions in the devices' ABI (layouts above).
for t in $LAYOUT_TARGETS; do
  [[ " $TARGETS " == *" $t "* ]] || abi_facts "$t" "$WORK/abi-$t.txt" || { echo "FAIL  the ABI probe does not compile for $t"; status=1; }
done
layouts "$LAYOUT_TABLE" "$MC_WORK/used-types.txt" "$MC_WORK/abi-types.txt" || status=1
echo "device check: $(( $(date +%s) - start )) s"
[ $SELF_TEST = 1 ] || exit $status
layout_selftests || selftest_layout_failures=$?

# --- The self-test. ---------------------------------------------------------------
# A copy of the tree (links, the changed files copied) in which a rendered
# function gets lines that depend on the configuration; its sidecar copy
# (in a copy of the annotated directory) follows, so that the renderer's
# drift check would pass. Each mutant must be reported as an unlisted
# difference on the device; the stale-entry test removes nothing from the
# source but lists a difference that does not exist.
selftest_failures=0
# On the first target only (the comparison is the same code for each).
TARGETS="${TARGETS%% *}"
mutant() {
  local name="$1" file="$2" sidecar="$3" from="$4" to="$5" expect="$6"
  local m="$WORK/self-test/$name"
  rm -rf "$m"
  mkdir -p "$m/tree" "$m/annotated"
  local d
  for d in $(ls -A "$REPO_ROOT"); do
    [ "$d" = src ] || [ "$d" = .git ] || ln -s "$REPO_ROOT/$d" "$m/tree/$d"
  done
  cp -rs "$REPO_ROOT/src" "$m/tree/src"
  rm "$m/tree/$file"
  FROM="$from" TO="$to" perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' \
    "$REPO_ROOT/$file" > "$m/tree/$file" || { echo "self-test FAIL  $name: the change does not apply once to $file"; return 1; }
  cp -r "$ANNOTATED_DIR"/. "$m/annotated/"
  if [ -n "$sidecar" ]; then
    FROM="$from" TO="$to" perl -0pi -e '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' \
      "$m/annotated/$sidecar" || { echo "self-test FAIL  $name: the change does not apply once to $sidecar"; return 1; }
  fi
  local out
  out="$(check "$m/tree" "$m/annotated" "$TABLE" "$m/work")"
  if [ $? -ne 0 ] && grep -qE "$expect" <<< "$out"; then
    echo "self-test ok    $name: $(grep -m1 -E "$expect" <<< "$out" | cut -c1-200)"
  else
    echo "self-test FAIL  $name: not reported (expected /$expect/):"
    printf '%s\n' "$out" | awk 'NR <= 10'
    selftest_failures=$((selftest_failures + 1))
  fi
}
# A conditional inside a rendered function (FreeList::add_region, proved by
# free-list-search): the device takes the other branch.
mutant conditional src/third_party/dartino/object_memory.h heap/free_list.render \
  "    int bucket = WORD_BITS - Utils::clz(free_size) - 1;" \
  "    int bucket = WORD_BITS - Utils::clz(free_size) - 1;
#ifdef TOIT_FREERTOS
    free_size &= ~static_cast<uword>(7);
#endif" \
  "FAIL  toit::FreeList::add_region .* differs on esp32 and is not in the table"
# A macro the function uses that the device defines otherwise, outside the
# function (its tokens and the sidecar unchanged): UNREACHABLE, which
# rendered functions use (prims/gc_count.render, prims/time_info.render,
# decoder/message_decoder.render).
mutant macro src/top.h "" \
  "#define UNREACHABLE() FATAL(\"unreachable\")" \
  "#ifdef TOIT_FREERTOS
#define UNREACHABLE() FATAL(\"unreachable on the device\")
#else
#define UNREACHABLE() FATAL(\"unreachable\")
#endif" \
  "FAIL  .* differs on esp32 and is not in the table"
# The device's mktime failure test back to errno (the bug fixed on branch
# proofs/primitive-leftovers, README "Findings"): the device would compile
# text that is not proved.
mutant local-epoch-errno src/primitive_core.cc prims/local_epoch.render \
  "#if defined(TOIT_LINUX) || defined(TOIT_ESP32)" \
  "#ifdef TOIT_LINUX" \
  "FAIL  toit::primitive_seconds_since_epoch_local .* differs on esp32 and is not in the table"
# A `@device` sidecar's function that Clang's emulation of the firmware
# configuration preprocesses otherwise than the device GCC (a feature test
# -undef does not remove): its rendering would not be what the firmware
# compiles.
mutant device-clang-divergence src/os_esp32.cc prims/platform_esp32.render \
  '  return "FreeRTOS";' \
  '#if __has_builtin(__builtin_ia32_pause)
  return "FreeRTOS?";
#endif
  return "FreeRTOS";' \
  "FAIL  toit::OS::get_platform .* differs on esp32 and is not in the table"
# A stale entry: a difference the table lists that does not exist.
m="$WORK/self-test/stale"
mkdir -p "$m"
cp "$TABLE" "$m/table.toml"
printf '\n[[difference]]\nsidecar = "heap/free_list.render"\nfunction = "toit::FreeList::add_region"\ntarget = "esp32"\ndigest = "0000000000000000"\nreason = "self-test"\n' >> "$m/table.toml"
out="$(check "$REPO_ROOT" "$ANNOTATED_DIR" "$m/table.toml" "$m/work")"
if [ $? -ne 0 ] && grep -q 'stale entry: toit::FreeList::add_region' <<< "$out"; then
  echo "self-test ok    stale: $(grep -m1 'stale entry' <<< "$out")"
else
  echo "self-test FAIL  stale: a listed difference that does not exist was not reported:"
  printf "%s\n" "$out" | awk "NR <= 10"
  selftest_failures=$((selftest_failures + 1))
fi
echo "device check with self-test: $(( $(date +%s) - start )) s"
selftest_failures=$((selftest_failures + ${selftest_layout_failures:-0}))
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  device check self-test: $selftest_failures"
  exit 1
fi
exit $status
