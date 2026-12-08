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

# The model-checker jobs and the renderings under the device configuration
# (README, "The device configuration": "The model-checker jobs"). A job is
# established for the configuration its command line compiles (run.sh
# --list); the classic ESP32 has 32-bit words, 4 KB pages and its own
# branches (TOIT_FREERTOS, TOIT_ESP32, Kconfig values). For every
# model-checker job of 32-bit words (kind `job`, ABI ILP32) this finds:
#   pages     whether the code reachable from the harness's main (symbol
#             references in Clang's LLVM IR, -O0, the job's -I/-D) compiles
#             to other instructions or data with 4 KB pages
#             (-DTOIT_HOST_SMALL_PAGES) than with the job's own;
#   branches  whether a function reachable from main (its source range from
#             the IR's debug information) preprocesses to other tokens with
#             the firmware's compile command of each device TARGET (device
#             GCC, verified/tools/device_config.sh: the classic ESP32, the
#             ESP32-S3, the ESP32-C6, the EC618) than in the job's own
#             configuration with 4 KB pages (needs ESP-IDF, the EC618's GCC;
#             else that target is skipped with a SKIP line);
#   abi       whether the reachable definitions, or the struct types they
#             use, compile otherwise with the devices' struct layout (Clang's
#             -malign-double: int64, uint64 and double 8-aligned in structs,
#             as on Xtensa, RISC-V and ARM EABI; i686 aligns them to 4),
#             alignment hints, dereferenceable sizes and struct field
#             indices aside (the model checkers address a member by name);
#   char      the same with the devices' unsigned plain char
#             (-funsigned-char);
# and requires each such family to have a run in the device configuration:
#   pages     a job FAMILY/ILP32-4k (-DTOIT_HOST_SMALL_PAGES) or
#             FAMILY/ILP32-esp32 (the ESP32 configuration, run.sh
#             ESP32_CONFIG),
#   branches  a job FAMILY/ILP32-esp32 (it covers the other targets where
#             their text of the function is the ESP32's),
#   abi, char a job FAMILY/ILP32-abi (run.sh DEVICE_ABI_FLAGS),
# or an entry of device-coverage.txt that says why none is needed (another
# job covers it, the code is not compiled for the devices, the property
# does not depend on it). An unlisted sensitive family fails, and so does a
# listed entry that is no longer needed (the family is not sensitive, or has
# its variant now). The variants' command lines must have their
# configuration's flags.
# The renderings: every VeriFast rendering whose text uses a name whose
# definition (macro, fixpoint, predicate, lemma, function contract) depends,
# transitively, on the page size must be verified with the devices' page
# size too (run.sh's `device_entries pages` group), or be listed in
# device-coverage.txt (`vf-pages`).
#
# Usage: device-mc-check.sh [--targets "T..."] [--table FILE] [--work DIR]
#                           [--list FILE] [--jobs N] [--self-test]
#   --targets    the device configurations (default: esp32 esp32s3 esp32c6
#                ec618; the first is the ILP32-esp32 variants' reference).
#   --list FILE  a run.sh --list output to use instead of listing anew.
# Writes WORK/report.tsv: FAMILY, pages, branches(N:TARGETS), abi, char,
# and the coverage of each; WORK/abi-types.txt, the struct types whose
# layout differs (device-check.sh's layout probe).
# Exit status: 0 when every sensitive family is covered or listed; 1 otherwise.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
TARGETS="esp32 esp32s3 esp32c6 ec618"
TABLE="$ANNOTATED_DIR/device-coverage.txt"
WORK="$ACXX_WORK/device-mc"
LISTING=""
NJOBS="${DEVICE_MC_JOBS:-8}"
SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --target|--targets) shift; TARGETS="$1" ;;
    --table) shift; TABLE="$1" ;;
    --work) shift; WORK="$1" ;;
    --list) shift; LISTING="$1" ;;
    --jobs) shift; NJOBS="$1" ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
CLANG="${CLANG:-clang}"
mkdir -p "$WORK"
start=$(date +%s)

if [ -z "$LISTING" ]; then
  LISTING="$WORK/jobs.tsv"
  "$ANNOTATED_DIR/run.sh" --list > "$LISTING" 2> "$WORK/list.log" || { echo "FAIL  run.sh --list (see $WORK/list.log)"; exit 1; }
fi

# The device compile commands (a configured firmware build per target), or
# none: WORK/device-TARGET.cmd. The first target's is the reference of the
# ILP32-esp32 variants (they are the classic ESP32's configuration): another
# target's difference is covered by them when its device text is the same.
rm -f "$WORK"/device-*.cmd "$WORK/device.cmd"
CHECKED_TARGETS=""
for t in $TARGETS; do
  DEVICE_WORDS=()
  if out="$("$REPO_ROOT/verified/tools/device_config.sh" "$t" 2>&1)"; then
    mapfile -t DEVICE_WORDS < <("$REPO_ROOT/verified/tools/device_config.sh" --command "$t" src/process.cc)
  fi
  if [ ${#DEVICE_WORDS[@]} -gt 0 ]; then
    printf '%s\n' "${DEVICE_WORDS[@]}" > "$WORK/device-$t.cmd"
    CHECKED_TARGETS="$CHECKED_TARGETS $t"
    [ -s "$WORK/device.cmd" ] || cp "$WORK/device-$t.cmd" "$WORK/device.cmd"
  else
    echo "SKIP  branches on $t: no device configuration ($(head -1 <<< "$out"))"
  fi
done
CHECKED_TARGETS="${CHECKED_TARGETS# }"

# ESBMC's intrinsics as declarations, for compiling the harnesses with Clang.
cat > "$WORK/esbmc_intrinsics.h" <<'EOF'
#ifdef __cplusplus
extern "C" {
void __ESBMC_assert(bool c, const char* msg);
void __ESBMC_assume(bool c);
bool __ESBMC_same_object(const void* a, const void* b);
}
#else
void __ESBMC_assert(_Bool c, const char* msg);
void __ESBMC_assume(_Bool c);
_Bool __ESBMC_same_object(const void* a, const void* b);
#endif
EOF

# reach.awk FILE.ll: the definitions (functions, global variables) reachable
# from @main by symbol references, normalized (debug records, attribute
# groups and linkage details removed), each as "@@ NAME" and its lines.
cat > "$WORK/reach.awk" <<'EOF'
function refs(line, from,   m, rest) {
  rest = line
  while (match(rest, /@("[^"]+"|[-A-Za-z$._0-9]+)/, m)) {
    if (m[1] != from) edge[from] = edge[from] SUBSEP m[1]
    rest = substr(rest, RSTART + RLENGTH)
  }
}
function norm(line) {
  gsub(/, !dbg ![0-9]+/, "", line); gsub(/ !dbg ![0-9]+/, "", line)
  gsub(/, ![a-z_.]+ ![0-9]+/, "", line)
  gsub(/ #[0-9]+/, "", line)
  gsub(/ comdat(\([^)]*\))?/, "", line)
  gsub(/ (dso_local|local_unnamed_addr|unnamed_addr)/, "", line)
  sub(/[ \t]+$/, "", line)
  return line
}
/^define / { match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(/, m); cur = m[1]; body[cur] = norm($0); def[cur] = 1; infn = 1; next }
infn {
  if ($0 ~ /^ *#dbg_/ || $0 ~ /call void @llvm\.dbg\./) next
  body[cur] = body[cur] "\n" norm($0); refs($0, cur)
  if ($0 ~ /^}/) infn = 0
  next
}
/^@/ { match($0, /^@("[^"]+"|[-A-Za-z$._0-9]+)/, m); g = m[1]; body[g] = norm($0); def[g] = 1; refs(substr($0, RLENGTH + 1), g); next }
END {
  queue[0] = "main"; seen["main"] = 1; n = 1
  for (i = 0; i < n; i++) {
    k = split(edge[queue[i]], e, SUBSEP)
    for (j = 2; j <= k; j++) if (!(e[j] in seen)) { seen[e[j]] = 1; queue[n++] = e[j] }
  }
  for (i = 0; i < n; i++) if (queue[i] in def) print "@@ " queue[i] "\n" body[queue[i]]
}
EOF

# types.awk FILE.ll REACH: the named struct types the definitions of REACH
# (reach.awk's output) use, transitively, each as "@@ %NAME" and its
# definition; then REACH itself with the alignment of memory operations
# dropped (`align N`: -malign-double raises it for every 64-bit access, a
# hint that changes no value; the layout shows in the types and in the
# constants). For the device ABI dimensions (abi, char).
cat > "$WORK/types.awk" <<'EOF'
function trefs(line,   m, rest) {
  rest = line
  while (match(rest, /%("[^"]+"|[-A-Za-z$._0-9]+)/, m)) {
    if (m[1] in tdef && !(m[1] in tseen)) { tseen[m[1]] = 1; tqueue[tn++] = m[1] }
    rest = substr(rest, RSTART + RLENGTH)
  }
}
function noalign(line,   pre, m) {
  gsub(/,? align [0-9]+/, "", line)
  # So are the parameters' dereferenceable sizes (the object's sizeof).
  gsub(/ dereferenceable(_or_null)?\([0-9]+\)/, "", line)
  # A field or element of a named struct type by its index: the model
  # checkers address it by name and lay the struct out themselves (README,
  # "The device ABI"); padding the other ABI inserts renumbers the fields.
  if (match(line, /getelementptr( (inbounds|nuw|nusw|inrange\([^)]*\)))* \(?%("[^"]+"|[-A-Za-z$._0-9]+), /)) {
    pre = substr(line, 1, RSTART + RLENGTH - 1); line = substr(line, RSTART + RLENGTH)
    gsub(/i(8|16|32|64) -?[0-9]+/, "i# #", line)
    line = pre line
  }
  return line
}
FNR == 1 { f++ }
f == 1 && /^%("[^"]+"|[-A-Za-z$._0-9]+) = type / { match($0, /^%("[^"]+"|[-A-Za-z$._0-9]+)/, m); tdef[m[1]] = $0; next }
f == 2 { body[n2++] = noalign($0); trefs($0) }
END {
  for (i = 0; i < tn; i++) trefs(tdef[tqueue[i]])
  k = 0; for (i = 0; i < tn; i++) names[k++] = tqueue[i]
  asort(names)
  for (i = 1; i <= k; i++) print "@@ %" names[i] "\n" tdef[names[i]]
  for (i = 0; i < n2; i++) print body[i]
}
EOF

# srclines.awk -v root=R -v work=W FILE.i: per source line of the sources
# (src/, the harnesses, the extractions under W) the tokens of its
# preprocessed text joined, whitespace removed, integer literals by value.
cat > "$WORK/srclines.awk" <<'EOF'
function norm(t,   out, m, v) {
  out = ""
  while (match(t, /(^|[^A-Za-z0-9_.])(0[xX][0-9a-fA-F]+|[0-9]+)[uUlL]*/, m)) {
    v = m[2]
    if (v ~ /^0[xX]/) v = sprintf("%d", strtonum(v)); else { sub(/^0+/, "", v); if (v == "") v = "0" }
    out = out substr(t, 1, RSTART - 1) m[1] v
    t = substr(t, RSTART + RLENGTH)
  }
  return out t
}
/^# [0-9]+ "/ {
  file = $3; gsub(/"/, "", file); line = $2 + 0
  while (file ~ /\/[^\/.][^\/]*\/\.\.\//) sub(/\/[^\/.][^\/]*\/\.\.\//, "/", file)
  insrc = index(file, root "/src/") == 1 || index(file, root "/verified/cxx/harness/") == 1 || (work != "" && index(file, work "/") == 1)
  if (insrc && index(file, root "/") == 1) file = substr(file, length(root) + 2)
  next
}
/^#(pragma|ident)/ { if (insrc) line++; next }
{
  if (insrc) {
    t = $0
    # Section attributes (IRAM placement) are not meaning (device-check.sh).
    gsub(/__attribute__ *\(\( *section *\([^)]*\) *\)\)/, "", t)
    gsub(/[ \t]+/, "", t)
    # newlib's standard streams are macros.
    while (match(t, /\(\(\(__getreent\(\)\)\)->_std(err|out|in)\)/, sm)) t = substr(t, 1, RSTART - 1) "std" sm[1] substr(t, RSTART + RLENGTH)
    # (The newlib of the EC618 toolchain, without a reentrancy hook.)
    while (match(t, /\(_impure_ptr->_std(err|out|in)\)/, sm)) t = substr(t, 1, RSTART - 1) "std" sm[1] substr(t, RSTART + RLENGTH)
    if (t != "") { k = file ":" line; if (!(k in text)) order[n++] = k; text[k] = text[k] t }
  }
  line++
}
END {
  for (i = 0; i < n; i++) {
    t = norm(text[order[i]])
    # A literal in parentheses or not (glibc and newlib write the limits
    # macros otherwise).
    # newlib writes the minimum of a signed type as (-MAX-1).
    while (match(t, /\(-[0-9]+-1\)/, mm)) { v = substr(t, RSTART + 2, RLENGTH - 5); t = substr(t, 1, RSTART - 1) "-" sprintf("%d", v + 1) substr(t, RSTART + RLENGTH) }
    while (match(t, /\(-?[0-9]+\)/)) t = substr(t, 1, RSTART - 1) substr(t, RSTART + 1, RLENGTH - 2) substr(t, RSTART + RLENGTH)
    print order[i] "\t" t
  }
}
EOF

# analyze NAME COMMAND: one job.
analyze() {
  local name="$1" cmdline="$2" tag="${1//\//_}" w words=() jargs=() harness="" lang=c++ std=-std=c++11 small=()
  local d="$WORK/jobs"
  eval "words=($cmdline)"
  for w in "${words[@]:1}"; do
    case "$w" in
      -DMBEDTLS_CONFIG_FILE=*) ;;
      -I*|-D*) jargs+=("$w") ;;
      ../harness/*) harness="$ANNOTATED_DIR/$w" ;;
    esac
  done
  [ -n "$harness" ] || { echo "nonharness" > "$d/$tag.status"; return 0; }
  [[ "$harness" == *.c ]] && { lang=c; std=-std=c11; }
  local mbed="-DMBEDTLS_CONFIG_FILE=\"$REPO_ROOT/mbedtls/include/toit_config.h\""
  local common=(-include "$WORK/esbmc_intrinsics.h" -x "$lang" "$std" -w --target=i686-linux-gnu "${jargs[@]}" "$mbed")
  local ir=(-O0 -g -S -emit-llvm -fno-exceptions -fno-rtti -Xclang -disable-llvm-passes)
  if printf '%s\n' "${jargs[@]}" | grep -qxE -- '-D(TOIT_FREERTOS|__FREERTOS__|TOIT_HOST_SMALL_PAGES)'; then
    # Already a device configuration's page size.
    small=()
  else
    small=(-DTOIT_HOST_SMALL_PAGES)
  fi
  (cd "$ANNOTATED_DIR" && "$CLANG" "${common[@]}" "${ir[@]}" "$harness" -o "$d/$tag.ll") 2> "$d/$tag.err" ||
    { echo "compile-error" > "$d/$tag.status"; return 0; }
  awk -f "$WORK/reach.awk" "$d/$tag.ll" > "$d/$tag.reach"
  local ref="$d/$tag.ll"
  : > "$d/$tag.pages"
  if [ ${#small[@]} -gt 0 ]; then
    (cd "$ANNOTATED_DIR" && "$CLANG" "${common[@]}" "${small[@]}" "${ir[@]}" "$harness" -o "$d/$tag.4k.ll") 2>> "$d/$tag.err" ||
      { echo "compile-error-4k" > "$d/$tag.status"; return 0; }
    awk -f "$WORK/reach.awk" "$d/$tag.4k.ll" > "$d/$tag.4k.reach"
    awk 'FNR == 1 { f++ } /^@@ / { cur = $2; names[cur] = names[cur] f; next } { b[f, cur] = b[f, cur] "\n" $0 }
         END { for (n in names) if (names[n] != "12" || b[1, n] != b[2, n]) print n }' "$d/$tag.reach" "$d/$tag.4k.reach" | sort > "$d/$tag.pages"
    ref="$d/$tag.4k.ll"
  fi
  # The device ABI (README, "The device ABI"): the same compilation with the
  # devices' 64-bit alignment (-malign-double: int64, uint64 and double
  # 8-aligned in structs, as on Xtensa, RISC-V and ARM EABI; i686 aligns
  # them to 4) and with the devices' unsigned plain char (-funsigned-char).
  # A family whose reachable definitions or the struct types they use differ
  # is sensitive in that dimension.
  awk -f "$WORK/types.awk" "$d/$tag.ll" "$d/$tag.reach" > "$d/$tag.treach"
  local dim vflag
  for dim in abi char; do
    case $dim in abi) vflag=-malign-double ;; char) vflag=-funsigned-char ;; esac
    : > "$d/$tag.$dim"
    (cd "$ANNOTATED_DIR" && "$CLANG" "${common[@]}" "$vflag" "${ir[@]}" "$harness" -o "$d/$tag.$dim.ll") 2>> "$d/$tag.err" ||
      { echo "compile-error-$dim" > "$d/$tag.status"; return 0; }
    awk -f "$WORK/reach.awk" "$d/$tag.$dim.ll" > "$d/$tag.$dim.reach"
    awk -f "$WORK/types.awk" "$d/$tag.$dim.ll" "$d/$tag.$dim.reach" > "$d/$tag.$dim.treach"
    awk 'FNR == 1 { f++ } /^@@ / { cur = $2; names[cur] = names[cur] f; next } { b[f, cur] = b[f, cur] "\n" $0 }
         END { for (n in names) if (names[n] != "12" || b[1, n] != b[2, n]) print n }' "$d/$tag.treach" "$d/$tag.$dim.treach" | sort > "$d/$tag.$dim"
    rm -f "$d/$tag.$dim.ll" "$d/$tag.$dim.reach"
  done
  : > "$d/$tag.branches"
  # A job compiled with TOIT_FREERTOS is a device configuration's own job (it
  # names its configuration: the chip, the options); only the hosts' jobs are
  # compared with the firmware's.
  local device_job=0
  printf '%s\n' "${jargs[@]}" | grep -qxE -- '-D(TOIT_FREERTOS|__FREERTOS__)' && device_job=1
  if [ -s "$WORK/device.cmd" ] && [ "$lang" = c++ ] && [ $device_job = 0 ]; then
    # The reachable functions' source ranges (the 4 KB build's debug
    # information; a range ends at the brace that closes the definition).
    awk -f "$WORK/reach.awk" "$ref" | sed -n 's/^@@ //p' | sort -u > "$d/$tag.names"
    awk -v reach="$d/$tag.names" '
      BEGIN { while ((getline r < reach) > 0) R[r] = 1 }
      /^define / && match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(.* !dbg !([0-9]+) /, m) { sp[m[2]] = m[1] }
      /^![0-9]+ = !DIFile\(/ { match($0, /^!([0-9]+)/, k); match($0, /filename: "([^"]*)"/, f); match($0, /directory: "([^"]*)"/, dd)
        p = f[1]; if (p !~ /^\//) p = dd[1] "/" p; file[k[1]] = p }
      /^![0-9]+ = distinct !DISubprogram\(/ { match($0, /^!([0-9]+)/, k); match($0, /file: !([0-9]+)/, f); match($0, /line: ([0-9]+)/, l)
        sfile[k[1]] = f[1]; sline[k[1]] = l[1] }
      END { for (q in sp) if (sp[q] in R && file[sfile[q]] !~ /\/verified\/cxx\/(annotated\/\.\.\/)?harness\//) print file[sfile[q]] "\t" sline[q] "\t" sp[q] }' "$ref" |
    awk -v root="$REPO_ROOT/" '
      function load(p,   l, i) { if (p in loaded) return; loaded[p] = 1; i = 0; while ((getline l < p) > 0) src[p, ++i] = l; close(p); nlines[p] = i }
      { p = $1; s = $2 + 0
        while (p ~ /\/[^\/.][^\/]*\/\.\.\//) sub(/\/[^\/.][^\/]*\/\.\.\//, "/", p)
        load(p); depth = 0; opened = 0; e = s
        for (i = s; i <= nlines[p]; i++) {
          t = src[p, i]; gsub(/"([^"\\]|\\.)*"/, "", t); gsub(/'"'"'([^'"'"'\\]|\\.)*'"'"'/, "", t); sub(/\/\/.*/, "", t)
          o = gsub(/\{/, "{", t); c = gsub(/\}/, "}", t)
          depth += o - c; if (o > 0) opened = 1
          if ((opened && depth <= 0) || i - s > 3000) { e = i; break }
        }
        rel = p; if (index(rel, root) == 1) rel = substr(rel, length(root) + 1)
        print rel "\t" s "\t" e "\t" $3 }' | sort > "$d/$tag.funcs"
    # Preprocessed: the job's configuration with 4 KB pages, and the device.
    (cd "$ANNOTATED_DIR" && "$CLANG" "${common[@]}" "${small[@]}" -E "$harness" -o "$d/$tag.host.i") 2>> "$d/$tag.err" ||
      { echo "preprocess-error" > "$d/$tag.status"; return 0; }
    awk -M -v root="$REPO_ROOT" -v work="$ACXX_WORK" -f "$WORK/srclines.awk" "$d/$tag.host.i" > "$d/$tag.host.txt"
    local djargs=() t
    for w in "${jargs[@]}"; do [ "$w" = -DTOIT_HOST_SMALL_PAGES ] || djargs+=("$w"); done
    # Each device: lines `FUNCTION<TAB>FILE:LINE<TAB>TARGET<TAB>DIGEST`, the
    # digest of the function's device text (the same digest on two targets:
    # the same text).
    for t in $CHECKED_TARGETS; do
      local dw=() dargs=() skip=0
      mapfile -t dw < "$WORK/device-$t.cmd"
      for w in "${dw[@]:1}"; do
        if [ $skip = 1 ]; then skip=0; continue; fi
        case "$w" in -o|-c) skip=1; continue ;; */src/process.cc|-fdiagnostics-color=*) continue ;; esac
        dargs+=("$w")
      done
      if (cd "$ANNOTATED_DIR" && "${dw[0]}" -include "$WORK/esbmc_intrinsics.h" "${djargs[@]}" "${dargs[@]}" -w -E "$harness" -o "$d/$tag.device.i") 2>> "$d/$tag.err"; then
        awk -M -v root="$REPO_ROOT" -v work="$ACXX_WORK" -f "$WORK/srclines.awk" "$d/$tag.device.i" > "$d/$tag.device-$t.txt"
        awk -F'\t' '
          FILENAME == ARGV[1] { file[FNR] = $1; s[FNR] = $2; e[FNR] = $3; nm[FNR] = $4; n = FNR; next }
          { split($1, a, ":"); k = a[1] SUBSEP (a[2] + 0); if (FILENAME == ARGV[2]) H[k] = $2; else D[k] = $2 }
          END { for (i = 1; i <= n; i++) { th = ""; td = ""
                  for (l = s[i]; l <= e[i]; l++) { k = file[i] SUBSEP l; th = th H[k]; td = td D[k] }
                  if (th != td) print nm[i] "\t" file[i] ":" s[i] "\t" td } }' "$d/$tag.funcs" "$d/$tag.host.txt" "$d/$tag.device-$t.txt" |
          while IFS=$'\t' read -r fn loc text; do
            printf '%s\t%s\t%s\t%s\n' "$(c++filt <<< "${fn//\"/}" | sed 's/(anonymous namespace)/anon/g; s/(.*//; s/ /_/g')" "$loc" "$t" "$(cksum <<< "$text" | cut -d' ' -f1)"
          done | sort -u >> "$d/$tag.branches"
      else
        # The harness does not compile for the device: it uses the hosts'
        # code (the first error names what).
        printf 'DEVICE-DOES-NOT-COMPILE\t%s\t%s\t0\n' "$(grep -m1 'error' "$d/$tag.err" | sed "s|$REPO_ROOT/||g" | tr '\t' ' ' | cut -c1-200)" "$t" >> "$d/$tag.branches"
      fi
      rm -f "$d/$tag.device.i"
    done
    rm -f "$d/$tag.host.i"
  fi
  rm -f "$d/$tag.ll" "$d/$tag.4k.ll"
  echo "ok" > "$d/$tag.status"
}

# check LISTING TABLE OUT: the verdicts (the analyses are in $WORK/jobs).
check() {
  local listing="$1" table="$2" out="$3"
  local esp32="no"
  [ -s "$WORK/device.cmd" ] && esp32=yes
  awk -F'\t' -v jobs="$WORK/jobs" -v table="$table" -v branches_checked="$esp32" -v out="$out" \
      -v reftarget="${CHECKED_TARGETS%% *}" '
    function demangle_free(s) { return s }
    # sensitive DIM: the definitions of the family that differ in the device
    # ABI dimension DIM (abi, char; the struct types alone do not count).
    function sensitive(dim,   l, n) {
      n = 0
      while ((getline l < (jobs "/" tag "." dim)) > 0) if (l !~ /^%/) n++
      close(jobs "/" tag "." dim)
      return n
    }
    BEGIN {
      while ((getline l < table) > 0) {
        if (l ~ /^[ \t]*(#|$)/) continue
        n = split(l, w, /[ \t]+/)
        fam = w[1]; dim = w[2]; verb = w[3]
        key = fam SUBSEP dim
        if (dim == "branches") { key = key SUBSEP w[3]; verb = w[4] }
        entry[key] = verb; entry_line[key] = l; used[key] = 0
        if (verb == "covered-by") cover[key] = (dim == "branches") ? w[5] : w[4]
        else if (verb != "reviewed") { print "FAIL  device-coverage.txt: neither covered-by nor reviewed: " l; failures++ }
      }
    }
    { name = $1; split(name, a, "/"); fam = a[1]; abi = a[2]
      kind = $3; cmd = $4
      listed[name] = cmd
      if (kind != "job") next
      if (abi == "ILP32-4k") { has4k[fam] = 1; if (cmd !~ /--32 / || cmd !~ /-DTOIT_HOST_SMALL_PAGES/) { print "FAIL  " name ": an ILP32-4k variant without --32 -DTOIT_HOST_SMALL_PAGES"; failures++ } }
      if (abi == "ILP32-esp32") { hasesp[fam] = 1; if (cmd !~ /--32 / || cmd !~ /-DESP_PLATFORM / || cmd !~ /-D__FREERTOS__ / || cmd !~ /-DCXXV_ESP32_CONFIG /) { print "FAIL  " name ": an ILP32-esp32 variant without the ESP32 configuration"; failures++ } }
      if (abi == "ILP32-abi") { hasabi[fam] = 1; if (cmd !~ /--32 / || cmd !~ /-Wp\\?,-malign-double/ || cmd !~ /-funsigned-char/ || cmd !~ /-DTOIT_HOST_SMALL_PAGES/) { print "FAIL  " name ": an ILP32-abi variant without --32 -Wp,-malign-double -funsigned-char -DTOIT_HOST_SMALL_PAGES"; failures++ } }
      if (abi == "ILP32") base[fam] = name
    }
    END {
      for (fam in base) {
        tag = base[fam]; gsub(/\//, "_", tag)
        st = ""; getline st < (jobs "/" tag ".status"); close(jobs "/" tag ".status")
        if (st != "ok") { detail[fam] = st; if (st != "nonharness") { notanalyzed[fam] = st } }
        np = 0; while ((getline l < (jobs "/" tag ".pages")) > 0) np++; close(jobs "/" tag ".pages")
        pages = np > 0
        pcov = !pages ? "-" : (fam in has4k) ? "ILP32-4k" : (fam in hasesp) ? "ILP32-esp32" : ""
        if (pages && pcov == "") {
          k = fam SUBSEP "pages"
          if (k in entry) { used[k] = 1; pcov = entry[k] (entry[k] == "covered-by" ? " " cover[k] : "") }
          else { print "FAIL  " base[fam] ": its code depends on the page size (" np " definitions), no ILP32-4k or ILP32-esp32 run and no device-coverage.txt entry"; failures++; pcov = "GAP" }
        }
        bdetail = ""; bcov = "-"; gap = 0; nb = 0; esponly = 1
        if (branches_checked == "yes") {
          # Lines FUNCTION, FILE:LINE, TARGET, DIGEST (of the device text).
          split("", ref); split("", lines); nl = 0; split("", tgts)
          while ((getline l < (jobs "/" tag ".branches")) > 0) {
            lines[++nl] = l; split(l, b, "\t")
            if (b[3] == reftarget) ref[b[1]] = b[4]
          }
          close(jobs "/" tag ".branches")
          for (i = 1; i <= nl; i++) {
            nb++; split(lines[i], b, "\t"); f = b[1]; t = b[3]; tgts[t] = 1
            # The ILP32-esp32 variant compiles the classic ESP32: it covers
            # another target whose device text of the function is the same.
            if ((fam in hasesp) && (t == reftarget || ((f in ref) && ref[f] == b[4]))) continue
            esponly = 0
            k = fam SUBSEP "branches" SUBSEP f "@" t
            if (k in entry) { used[k] = 1; continue }
            k = fam SUBSEP "branches" SUBSEP f
            if (k in entry) { used[k] = 1; continue }
            {
              k2 = fam SUBSEP "branches" SUBSEP "*"
              if (k2 in entry) { used[k2] = 1; continue }
            }
            print "FAIL  " base[fam] ": " f " (" b[2] ") preprocesses otherwise on " t ", no ILP32-esp32 run (of the same text) and no device-coverage.txt entry"; failures++; gap = 1
          }
          tl = ""; for (t in tgts) tl = tl (tl == "" ? "" : ",") t
          bcov = nb == 0 ? "-" : ((fam in hasesp) && esponly) ? "ILP32-esp32" : gap ? "GAP" : (fam in hasesp) ? "ILP32-esp32+listed" : "listed"
        } else bcov = "not checked"
        # The device ABI: 64-bit struct members 8-aligned (abi) and unsigned
        # char (char) need the ILP32-abi variant or an entry.
        na = sensitive("abi"); nc = sensitive("char"); acov = "-"; ccov = "-"
        if (na > 0) {
          acov = (fam in hasabi) ? "ILP32-abi" : ""
          k = fam SUBSEP "abi"
          if (acov == "" && (k in entry)) { used[k] = 1; acov = entry[k] (entry[k] == "covered-by" ? " " cover[k] : "") }
          if (acov == "") { print "FAIL  " base[fam] ": its code depends on the devices'"'"' struct layout (" na " definitions differ with 8-aligned 64-bit members), no ILP32-abi run and no device-coverage.txt entry (abi)"; failures++; acov = "GAP" }
        }
        if (nc > 0) {
          ccov = (fam in hasabi) ? "ILP32-abi" : ""
          k = fam SUBSEP "char"
          if (ccov == "" && (k in entry)) { used[k] = 1; ccov = entry[k] (entry[k] == "covered-by" ? " " cover[k] : "") }
          if (ccov == "") { print "FAIL  " base[fam] ": its code depends on the signedness of char (" nc " definitions differ with unsigned char), no ILP32-abi run and no device-coverage.txt entry (char)"; failures++; ccov = "GAP" }
        }
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", fam, (pages ? "pages(" np ")" : "-"), (nb > 0 ? "branches(" nb ":" tl ")" : "-"),
          (na > 0 ? "abi(" na ")" : "-"), (nc > 0 ? "char(" nc ")" : "-"), pcov, bcov, acov, ccov > out
      }
      for (f in notanalyzed) {
        k = f SUBSEP "analysis"
        if (k in entry) { used[k] = 1; continue }
        print "FAIL  " base[f] ": not analyzed (" notanalyzed[f] ", see " jobs "), and no device-coverage.txt entry (analysis)"; failures++
      }
      for (k in entry) {
        split(k, p, SUBSEP)
        if (p[2] == "branches" && branches_checked != "yes") continue
        if (p[2] == "vf-pages") continue
        if (!used[k]) { print "FAIL  device-coverage.txt: stale or redundant entry (not sensitive, or covered by its own variant): " entry_line[k]; failures++ }
        if (entry[k] == "covered-by" && !(cover[k] in listed)) { print "FAIL  device-coverage.txt: covered by a job that does not exist: " entry_line[k]; failures++ }
      }
      exit failures > 0
    }' "$listing"
}

# vf_pages: the renderings that use a page-derived name, against run.sh's
# `device_entries pages` group and the table's vf-pages entries.
vf_pages() {
  local table="$1" runsh="${2:-$ANNOTATED_DIR/run.sh}" files f status=0
  files=$(cd "$ANNOTATED_DIR" && ls */*.gen.c */*.gen.h model/*.h */*.gh */*.c 2>/dev/null | grep -v '^tests/' | sort -u)
  (cd "$ANNOTATED_DIR" && awk '
    function flush() { if (name != "") print name "\t" body; name = ""; body = "" }
    /^#define [A-Za-z_][A-Za-z_0-9]*/ { flush(); match($0, /^#define ([A-Za-z_][A-Za-z_0-9]*)/, m); name = m[1]; body = substr($0, RLENGTH + 1); flush(); next }
    /(fixpoint|predicate|lemma|predicate_ctor|inductive)[^(]* [A-Za-z_][A-Za-z_0-9]*\(/ {
      flush(); match($0, /(fixpoint|predicate|lemma|predicate_ctor|inductive)[^(]* ([A-Za-z_][A-Za-z_0-9]*)\(/, m); name = m[2]; body = $0; next }
    /^[A-Za-z_].*[ *]([A-Za-z_][A-Za-z_0-9]*)\(.*\);[ \t]*$/ { flush(); match($0, /[ *]([A-Za-z_][A-Za-z_0-9]*)\(/, m); name = m[1]; body = ""; next }
    /^\/\/@/ && name != "" { body = body " " $0; next }
    /^[ \t]*$/ { flush(); next }
    name != "" { body = body " " $0; next }
    END { flush() }' $files) > "$WORK/vf-defs.tsv"
  awk -F'\t' '{ n[NR] = $1; b[NR] = $2; N = NR }
    END { S["TOIT_PAGE_SIZE"] = 1; S["TOIT_PAGE_SIZE_LOG2"] = 1; S["TOIT_PAGE_SIZE_LOG2_NAT"] = 1
          changed = 1
          while (changed) { changed = 0
            for (i = 1; i <= N; i++) { if (n[i] in S) continue
              k = split(b[i], w, /[^A-Za-z_0-9]+/)
              for (j = 1; j <= k; j++) if (w[j] in S) { S[n[i]] = 1; changed = 1; break } } }
          for (s in S) print s }' "$WORK/vf-defs.tsv" | sort > "$WORK/vf-page-names.txt"
  # The renderings device_entries verifies with the devices' page size.
  awk '/^defer device_entries pages/ { on = 1 } on { for (i = 1; i <= NF; i++) if ($i ~ /\.(gen\.)?c$/) print $i } on && !/\\$/ { on = 0 }' \
    "$runsh" | sort -u > "$WORK/vf-device-pages.txt"
  : > "$WORK/vf-report.txt"
  for f in $(cd "$ANNOTATED_DIR" && ls */*.gen.c */*.c | grep -v '^tests/' | sort -u); do
    local used
    used=$(awk 'NR == FNR { S[$1] = 1; next } { k = split($0, w, /[^A-Za-z_0-9]+/); for (j = 1; j <= k; j++) if (w[j] in S) U[w[j]] = 1 }
                END { for (u in U) printf "%s ", u }' "$WORK/vf-page-names.txt" "$ANNOTATED_DIR/$f")
    [ -n "$used" ] || continue
    if grep -qxF "$f" "$WORK/vf-device-pages.txt"; then
      echo "$f	device_entries	$used" >> "$WORK/vf-report.txt"
    elif grep -qE "^$f[[:space:]]+vf-pages[[:space:]]+reviewed[[:space:]]" "$table"; then
      echo "$f	listed	$used" >> "$WORK/vf-report.txt"
    else
      echo "FAIL  $f uses page-derived names ($used) and is not verified with the devices' page size (run.sh device_entries pages) nor listed (device-coverage.txt vf-pages)"
      status=1
    fi
  done
  # Stale vf-pages entries.
  while read -r f _; do
    awk -F'\t' -v f="$f" '$1 == f && $2 == "listed" { found = 1 } END { exit !found }' "$WORK/vf-report.txt" ||
      { echo "FAIL  device-coverage.txt: stale vf-pages entry: $f"; status=1; }
  done < <(grep -E '^[^#[:space:]]+[[:space:]]+vf-pages[[:space:]]' "$table")
  return $status
}

# The analyses, in parallel.
rm -rf "$WORK/jobs"
mkdir -p "$WORK/jobs"
export -f analyze
export WORK ANNOTATED_DIR REPO_ROOT CLANG ACXX_WORK CHECKED_TARGETS
awk -F'\t' '$3 == "job" && $1 ~ /\/ILP32$/ { print $1 "\t" $4 }' "$LISTING" |
  xargs -d '\n' -P "$NJOBS" -I{} bash -c 'IFS=$'"'"'\t'"'"' read -r n c <<< "$1"; analyze "$n" "$c"' _ {}

status=0
check "$LISTING" "$TABLE" "$WORK/report.tsv" || status=1
vf_pages "$TABLE" || status=1
sens=$(awk -F'\t' '$2 != "-" || $3 != "-" || $4 != "-" || $5 != "-"' "$WORK/report.tsv" | wc -l)
nabi=$(awk -F'\t' '$4 != "-"' "$WORK/report.tsv" | wc -l)
nchar=$(awk -F'\t' '$5 != "-"' "$WORK/report.tsv" | wc -l)
# The struct types whose layout differs with 8-aligned 64-bit members, in the
# code reachable from any 32-bit job (device-check.sh's layout probe reads it).
cat "$WORK"/jobs/*_ILP32.abi 2> /dev/null | sed -n 's/^%//p' | tr -d '"' |
  sed -E 's/\.[0-9]+$//; s/^(class|struct|union)\.//' | sort -u > "$WORK/abi-types.txt"
# The VM's struct types (namespace toit, the FFI's toit_v2_*) the reachable
# code of any 32-bit job uses, by their C++ names (template arguments are
# not in LLVM's type names).
cat "$WORK"/jobs/*_ILP32.treach 2> /dev/null | sed -n 's/^@@ %//p' | tr -d '"' |
  sed -E 's/\.[0-9]+$//; s/^(class|struct|union)\.//' | grep -E '^(toit::|toit_v2_)' | sort -u > "$WORK/used-types.txt"
# No harness views a polymorphic object (ESBMC lays it out otherwise than
# Clang) through its bytes or its sizeof but through the snapshot helper
# (poly-view-check.sh; with its self-test under --self-test).
pv_args=(--list "$LISTING" --work "$WORK/poly-view" --jobs "$NJOBS")
[ $SELF_TEST = 1 ] && pv_args+=(--self-test)
"$ANNOTATED_DIR/poly-view-check.sh" "${pv_args[@]}" || status=1
# No ESBMC input (jobs, findings, mutants) has a shape ESBMC 8.6 translates
# into another program: a template specialized with two lambdas of one
# function, a member access on a class-typed conditional
# (mc-pitfall-check.sh; with its self-test under --self-test).
mp_args=(--list "$LISTING" --work "$WORK/mc-pitfall" --jobs "$NJOBS")
[ $SELF_TEST = 1 ] && mp_args+=(--self-test)
"$ANNOTATED_DIR/mc-pitfall-check.sh" "${mp_args[@]}" || status=1
echo "device model-checker coverage: $(wc -l < "$WORK/report.tsv") families of 32-bit jobs, $sens configuration-sensitive ($nabi on the struct layout, $nchar on char's signedness; branches compared on: $CHECKED_TARGETS); renderings with page-derived names: $(wc -l < "$WORK/vf-report.txt") ($(( $(date +%s) - start )) s, report $WORK/report.tsv)"
[ $status = 0 ] && echo "ok    device model-checker coverage"
[ $SELF_TEST = 1 ] || exit $status

# --- Self-test: the check must fail when a family's device variant is gone,
# and when a table entry it needs is gone or one is stale. ---------------------
selftest_failures=0
selftest() {
  local label="$1" listing="$2" table="$3" expect="$4" out
  out="$(check "$listing" "$table" "$WORK/self-test-report.tsv" 2>&1)"
  if [ $? -ne 0 ] && grep -qE "$expect" <<< "$out"; then
    echo "self-test ok    $label: $(grep -m1 -E "$expect" <<< "$out" | cut -c1-160)"
  else
    echo "self-test FAIL  $label: not reported (expected /$expect/)"
    selftest_failures=$((selftest_failures + 1))
  fi
}
# (Both page-size runs of the family: its ILP32-esp32 run covers the page size too.)
grep -vP '^heap-quota-grow/ILP32-(4k|esp32)\t' "$LISTING" > "$WORK/self-test-no-4k.tsv"
selftest no-4k-variant "$WORK/self-test-no-4k.tsv" "$TABLE" "heap-quota-grow/ILP32: its code depends on the page size"
grep -vP '^mailbox-delivery/ILP32-esp32\t' "$LISTING" > "$WORK/self-test-no-esp32.tsv"
if [ -s "$WORK/device.cmd" ]; then
  selftest no-esp32-variant "$WORK/self-test-no-esp32.tsv" "$TABLE" "mailbox-delivery/ILP32: .* preprocesses otherwise on ${CHECKED_TARGETS%% *}"
fi
# The device ABI: a family whose struct layout or char use differs without
# its ILP32-abi variant, and a stale abi entry.
# A difference on another target than the classic ESP32 (ARM's aligned
# marking on the EC618) without its entry.
if [[ " $CHECKED_TARGETS " == *" ec618 "* ]]; then
  grep -v '^gc-mark-all branches toit::GcMetadata::mark_all@ec618 ' "$TABLE" > "$WORK/self-test-no-ec618.txt"
  selftest missing-ec618-entry "$LISTING" "$WORK/self-test-no-ec618.txt" "gc-mark-all/ILP32: toit::GcMetadata::mark_all .* preprocesses otherwise on ec618"
fi
grep -vP '^timer-init/ILP32-abi\t' "$LISTING" > "$WORK/self-test-no-abi.tsv"
selftest no-abi-variant "$WORK/self-test-no-abi.tsv" "$TABLE" "timer-init/ILP32: its code depends on the devices' struct layout"
grep -vP '^core-entry/ILP32-abi\t' "$LISTING" > "$WORK/self-test-no-abi-char.tsv"
selftest no-abi-char-variant "$WORK/self-test-no-abi-char.tsv" "$TABLE" "core-entry/ILP32: its code depends on the signedness of char"
{ cat "$TABLE"; echo "smi-cpp abi reviewed self-test"; } > "$WORK/self-test-stale-abi.txt"
selftest stale-abi-entry "$LISTING" "$WORK/self-test-stale-abi.txt" "stale or redundant entry.*smi-cpp abi"
grep -v '^snapshot-image-layout ' "$TABLE" > "$WORK/self-test-table.txt"
selftest missing-entry "$LISTING" "$WORK/self-test-table.txt" "snapshot-image-layout/ILP32: its code depends on the page size"
{ cat "$TABLE"; echo "smi-cpp pages reviewed self-test"; } > "$WORK/self-test-stale.txt"
selftest stale-entry "$LISTING" "$WORK/self-test-stale.txt" "stale or redundant entry.*smi-cpp pages"
# A rendering with page-derived names taken out of the device entries.
grep -v 'ffi/ILP32-device pass' "$ANNOTATED_DIR/run.sh" > "$WORK/self-test-run.sh"
out="$(vf_pages "$TABLE" "$WORK/self-test-run.sh" 2>&1)"
if [ $? -ne 0 ] && grep -q 'ffi/interpreter_v2.gen.c uses page-derived names' <<< "$out"; then
  echo "self-test ok    vf-pages: $(grep -m1 'ffi/interpreter_v2' <<< "$out" | cut -c1-120)"
else
  echo "self-test FAIL  vf-pages: a rendering missing from device_entries pages was not reported"
  selftest_failures=$((selftest_failures + 1))
fi
vf_pages "$TABLE" > /dev/null  # the report of the real run.sh again
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  device model-checker coverage self-test: $selftest_failures"
  exit 1
fi
exit $status
