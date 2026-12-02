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
TABLE="$ANNOTATED_DIR/device-differences.toml"
WORK="$ACXX_WORK/device-check"
REPORT=""
SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --self-test) SELF_TEST=1 ;;
    --targets) shift; TARGETS="$1" ;;
    --table) shift; TABLE="$1" ;;
    --work) shift; WORK="$1" ;;
    --report) shift; REPORT="$1" ;;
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
    "${words[0]}" "${args[@]}" -c "$ANNOTATED_DIR/abi-probe.cc" -o "$obj" || return 1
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
# or an entry of device-coverage.txt).
mc_args=()
[ $SELF_TEST = 1 ] && mc_args+=(--self-test)
"$ANNOTATED_DIR/device-mc-check.sh" --target "${TARGETS%% *}" "${mc_args[@]}" || status=1
echo "device check: $(( $(date +%s) - start )) s"
[ $SELF_TEST = 1 ] || exit $status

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
# function (its tokens and the sidecar unchanged).
mutant macro src/top.h "" \
  "#define USE(x) (void)(x)" \
  "#ifdef TOIT_FREERTOS
#define USE(x) (void)(0 ? (x) : (x))
#else
#define USE(x) (void)(x)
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
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  device check self-test: $selftest_failures"
  exit 1
fi
exit $status
