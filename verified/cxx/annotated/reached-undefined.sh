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

# Sourced by an area file whose jobs extract the functions under test from
# src/ by name, which calls reached_undefined after each job. (None does on
# this tree: the families it was written for, entry-glue*, entry-glue-call*
# and stack-view*, were retired with the C++ glue.) Run as a script, it is
# its own self-test (below).
#
# ESBMC takes a call of a function without a body for an arbitrary value and
# no effect, and only warns of it. When such a function is one under test that
# the extraction lost (its body moved to a new function: collect_minor and
# collect_minor_once), the job no longer checks it.
#
# The warning ("no body for function X#...") does not identify the function:
# X is the last type name in its signature if it has one (Process for every
# f(Process*, ...)), else its name without its class; nothing else is
# printed. So X is resolved: the harness is compiled with the job's options,
# and EVERY function without a body that the harness's text uses anywhere and
# that the warning can stand for must be known, by its qualified name. (Whether
# main can reach it is not asked: ESBMC calls virtual functions, of objects
# that are only declared too, that no symbol of the compiled harness leads to.
# Of two that share the warning nothing tells which one was reached: one that is
# not known is a failure.) Every text needs a function that explains it, and
# two different texts after the same X are two functions.
#
# Not seen:
#   - a virtual function without a body that no call names directly, of a class
#     whose table is not in the harness either, if a known function explains
#     its text;
#   - an overload lost where the known one has its body;
#   - what the mutants and the reach controls of these areas, and the jobs of
#     other areas, reach: only the jobs whose properties hold are checked, of
#     the families whose area file calls reached_undefined (all jobs:
#     cxx-mc-callee, which runs no checker);
#   - a list of known functions that grows without a reason: only its diff
#     shows it.
#
# What the warning can stand for is read off ESBMC's printed format (8.6.0).
# Checked by letting it print the text of 86 functions of different signatures
# (28 of them in the self-test): each must be a candidate for its own text, and
# is, at 32 and 64 bits. Repeat it when ESBMC is updated.
# The rule (no call graph, the text decides) is by the reviewer of
# review-entry-glue; added to it: operator(), anonymous namespaces, pointers to
# members, a class at the end of a function type, parameters of function types.

# esbmc_intrinsics FILE: ESBMC's intrinsics as declarations, for compiling
# the harnesses with Clang (as device-mc-check.sh writes them).
esbmc_intrinsics() {
  cat > "$1" <<'EOF'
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
}

# undefined_functions BITS OUT HARNESS [OPTIONS...]: the functions without a
# body that the harness uses, demangled with their parameters, into OUT; also
# those that only unused inline functions use (-femit-all-decls). Not in OUT:
# objects without a definition (a class's table or typeinfo).
undefined_functions() {
  local bits="$1" out="$2" harness="$3" w args=() target=x86_64-linux-gnu
  shift 3
  [ "$bits" = 32 ] && target=i686-linux-gnu
  for w in "${CXXV_FLAGS[@]}" -DTOIT_VERIFIED_CORE "-DCXXV_WORD_BITS=$bits" "$@"; do
    case "$w" in -I*|-D*|-U*|-Wp,*|-funsigned-char) args+=("$w") ;; esac
  done
  esbmc_intrinsics "$(dirname "$out")/esbmc_intrinsics.h" &&
  (cd "$ANNOTATED_DIR" && "${CLANG:-clang}" -x c++ -std=c++11 --target="$target" -O0 -femit-all-decls -S -emit-llvm -Xclang -disable-llvm-passes -w \
     -fno-exceptions -fno-threadsafe-statics -include "$(dirname "$out")/esbmc_intrinsics.h" "${args[@]}" \
     "../harness/$harness.cc" -o "$out.ll") 2> "$out.err" &&
  awk '
    /^declare / { match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(/, m); print m[1]; next }
    /^define / && /@main\(/ { main = 1 }
    END { if (!main) { print "no main" > "/dev/stderr"; exit 1 } }' "$out.ll" > "$out.raw" 2>> "$out.err" &&
  tr -d '"' < "$out.raw" | c++filt > "$out" && rm -f "$out.ll" "$out.raw" "$out.err"
}

# undefined_unknown TOKEN UNDEFINED KNOWN [TEXTS]: (TEXTS: the different texts
# that begin with TOKEN, one a line) the functions of the file UNDEFINED that a
# TEXT can stand for and that are not in the file KNOWN; a known name with two
# such functions (overloads) is not known. TOKEN is the function's own name, or
# it occurs among its parameters; and after that parameter come as many others
# as the TEXT has after TOKEN (each begins with a `#`, outside parentheses; the
# last `#` ends the list). That count is not used where it could mislead: with
# template arguments, a pointer to a member, a blank in the TEXT, or a TOKEN
# inside a function type. (A parameter of a function type has parentheses in
# the TEXT, unless it repeats an earlier type.) Also when there are fewer
# functions than texts: something is wrong with a text that nothing explains.
undefined_unknown() {
  awk -v token="$1" -v list="${4:-}" '
    # The parentheses inside a name, as braces.
    function plain(s) { gsub(/\(anonymous namespace\)/, "{anonymous}", s); sub(/operator\(\)/, "operator{}", s); return s }
    # after(TEXT): the parameters after TOKEN, or -1 for "cannot tell" (also
    # with a blank: ESBMC prints one for a type it has no code for).
    function after(t,   i, c, depth, count) {
      t = substr(t, length(token) + 1); count = depth = 0
      if (t !~ /^#/ || t ~ / / || token ~ /[^A-Za-z0-9_~]/) return -1
      for (i = 1; i <= length(t); i++) {
        c = substr(t, i, 1)
        if (c == "(") depth++; else if (c == ")") { if (--depth < 0) return -1 } else if (c == ">") return -1; else if (c == "#" && !depth) count++
      }
      return depth ? -1 : count - 1
    }
    # later(I): whether a parameter after the first I has a type of the VM that
    # none of those has: it, not TOKEN, would be the printed name.
    function later(i,   j, k, t, type, before) {
      for (j = 1; j <= i; j++) before = before " " P[j]
      for (j = i + 1; j <= N; j++)
        for (t = P[j]; match(t, /toit::[A-Za-z0-9_:]+/); t = substr(t, RSTART + RLENGTH)) {
          type = substr(t, RSTART, RLENGTH); sub(/^.*::/, "", type)
          if (before !~ ("(^|[^A-Za-z0-9_])" type "([^A-Za-z0-9_]|$)")) return 1
        }
      return 0
    }
    # called(I): whether a parameter after the first I has a function type, and
    # none of those has (the text can abbreviate a type that it repeats).
    function called(i,   j) {
      for (j = 1; j <= i; j++) if (P[j] ~ /\)\(/) return 0
      for (j = i + 1; j <= N; j++) if (P[j] ~ /\)\(/) return 1
      return 0
    }
    # possible(NAME, PARAMETERS, COUNT, PLAIN): whether COUNT parameters follow one that names TOKEN (all, for a
    # function named TOKEN), and, if the text is PLAIN (no parenthesis after TOKEN), none that it would print with one.
    function possible(name, parameters, count, plain_text,   i, c, depth) {
      if (count < 0 || name ~ /</ || parameters ~ /<|::\*/) return 1
      N = 1; depth = 0; P[1] = ""
      for (i = 2; i <= length(parameters); i++) {
        c = substr(parameters, i, 1)
        if (c == "(") depth++; else if (c == ")" && --depth < 0) break
        if (c == "," && !depth) P[++N] = ""; else P[N] = P[N] c
      }
      if (substr(parameters, i + 1) !~ /^( const| volatile| ?&&?)*$/) return 1  # Not the list of the parameters.
      if (N == 1 && P[1] == "") N = 0
      if (P[N] ~ /^ *[.][.][.]$/) N--
      if (base == token && N == count && !later(0) && !(plain_text && called(0))) return 1
      for (i = 1; i <= N; i++) if (N - i == count && P[i] ~ word && !later(i) && !(plain_text && called(i))) return 1
      return 0
    }
    BEGIN {
      # (Of a class at the end of a function type, "Q)", or before "...", "P.": the class.)
      if (token !~ /^operator[^A-Za-z0-9_]/ && match(token, /^[A-Za-z_][A-Za-z0-9_]*/)) token = substr(token, 1, RLENGTH)
      word = token ~ /^[A-Za-z0-9_]+$/ ? "(^|[^A-Za-z0-9_])" token "([^A-Za-z0-9_]|$)" : "^$x"  # (An operator is no class.)
      texts = split(list, text, "\n"); for (i = 1; i <= texts; i++) follow[i] = after(text[i])
    }
    FNR == NR { known[plain($0)] = 1; next }
    { name = line = plain($0); parameters = ""
      if (match(line, /\(/)) { name = substr(line, 1, RSTART - 1); parameters = substr(line, RSTART) }
      base = name; sub(/^.*::/, "", base)
      if (base != token && parameters !~ word) next
      fits = !texts
      for (i = 1; i <= texts; i++) if (possible(name, parameters, follow[i], text[i] !~ /[()]/)) fits = explained[i] = 1
      if (!fits) next
      candidates++
      if (!(name in known) || name in seen) print
      seen[name] = 1 }
    END { bad = candidates < (texts ? texts : 1); for (i = 1; i <= texts; i++) if (!explained[i]) bad = 1
      if (bad) print "a function that the compiled harness does not name" }' "$3" "$2" ||
    echo "any function: the candidates could not be determined"
}

# reached_undefined JOB ABI BITS SINCE KNOWN HARNESS [OPTIONS...]: fails when a
# run of the family JOB newer than the file SINCE reached a function without a
# body that may be another than those of the array named KNOWN (qualified
# names). After cpp_equivalence, with its HARNESS and OPTIONS: also its -4k,
# -abi and -esp32 runs.
reached_undefined() {
  local job="$1" abi="$2" bits="$3" since="$4" harness="$6" token name log variant extra out status=0
  local -n known_functions="$5"
  shift 6
  [ "${LIST:-0}" = 1 ] && return 0
  local variants="$abi"
  [ "$abi" = ILP32 ] && variants="ILP32 ILP32-4k ILP32-abi ILP32-esp32"
  for variant in $variants; do
    log="$ACXX_WORK/logs/$job-$(abi_tag "$variant" "$bits").log"
    [ "$log" -nt "$since" ] || continue
    grep -aq 'no body for function' "$log" || continue
    # The options that cpp_equivalence adds for the variant.
    extra=()
    if [ "$abi" = ILP32 ]; then
      case "$variant" in
        ILP32-4k) extra=(-DTOIT_HOST_SMALL_PAGES) ;;
        ILP32-abi) extra=("${DEVICE_ABI_FLAGS[@]}") ;;
        ILP32-esp32) extra=("${ESP32_CONFIG[@]}") ;;
      esac
    fi
    out="$log.undefined"
    mkdir -p "$out"
    printf '%s\n' "${known_functions[@]}" > "$out/known"
    if ! undefined_functions "$bits" "$out/functions" "$harness" "$@" "${extra[@]}"; then
      echo "FAIL  reached-undefined: $job/$variant: the harness does not compile, see $out/functions.err"
      status=1
      continue
    fi
    while IFS= read -r token; do
      while IFS= read -r name; do
        echo "FAIL  reached-undefined: $job/$variant reaches \"$token\", which may be $name: it has no body (extract it, stub it, or name it as known), see $log"
        status=1
      done < <(undefined_unknown "$token" "$out/functions" "$out/known" \
                 "$(sed -n 's/^.*no body for function \(.*\)$/\1/p' "$log" | sort -u | awk -F'#' -v t="$token" '$1 == t')")
    done < <(sed -n 's/^.*no body for function \([^#]*\).*$/\1/p' "$log" | sort -u)
  done
  return $status
}

# reached-undefined.sh --self-test [WORK]: ESBMC's own warnings (symbolic
# execution without the solver: seconds, under 1 GB) of a real job of this
# tree, timer-arm (ILP32), as it is, and with a function under test that its
# extraction lost: TimerEventSource::on_unregister_resource(Locker&,
# Resource*), which the warning calls "Resource". The same of a small harness
# with functions that share the printed name. And, on a list of functions, a
# method lost beside a known one of the same name and an overload of a known
# function.
reached_undefined_self_test() {
  local work bad=0 output
  work="${1:-$(mktemp -d)}"
  mkdir -p "$work" && work="$(cd "$work" && pwd)" || return 1
  ACXX_WORK="$work" LIST=0
  mkdir -p "$ACXX_WORK/logs"
  source "$ANNOTATED_DIR/../env.sh"
  # What reached_undefined uses of run.sh.
  abi_tag() { if [[ "$1" == *-* ]]; then echo "$2-${1#*-}"; else echo "$2"; fi; }  # (As run.sh's.)
  DEVICE_ABI_FLAGS=() ESP32_CONFIG=()
  cpp_equivalence() {
    local job="$1" bits="$3" harness="$4"
    shift 4
    (cd "$ANNOTATED_DIR" && "$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE \
       "--$bits" "-DCXXV_WORD_BITS=$bits" "$@" --program-only) > "$ACXX_WORK/logs/$job-$bits.log" 2>&1
    grep -q 'Symex completed' "$ACXX_WORK/logs/$job-$bits.log" || { echo "FAIL  $job: the symbolic execution did not finish"; return 1; }
  }
  # lose FILE START: removes the function whose definition starts with START.
  lose() {
    awk -v start="$2" 'index($0, start) == 1 { active = 1; found++ } !active { print } active && /^}/ { active = 0 } END { if (found != 1) exit 1 }' \
      "$1" > "$1.lost" && mv "$1.lost" "$1"
  }
  # expect WHAT PATTERN COMMAND...: it fails and says PATTERN; with an empty
  # PATTERN it passes and says nothing.
  expect() {
    local what="$1" pattern="$2" code=0
    shift 2
    output="$("$@")" || code=1
    if [ -z "$pattern" ]; then [ $code = 0 ] && [ -z "$output" ]; else [ $code = 1 ] && [[ "$output" == *"$pattern"* ]]; fi &&
      { echo "self-test ok    reached-undefined: $what"; return 0; }
    printf 'FAIL  reached-undefined self-test: %s\n%s\n' "$what" "$output"
    bad=1
  }
  # The job timer-arm/ILP32 with its extraction (run.sh's timer_arm_inputs,
  # read off run.sh) and its options; as it is it reaches no function without
  # a body, so nothing is known. LOST (optional): the start of a definition
  # that the extracted text loses.
  local REPO_ROOT
  REPO_ROOT="$(cd "$ANNOTATED_DIR/../../.." && pwd)"
  eval "$(sed -n '/^timer_arm_inputs() {$/,/^}$/p' "$ANNOTATED_DIR/run.sh")"
  declare -F timer_arm_inputs > /dev/null || { echo "FAIL  reached-undefined self-test: no timer_arm_inputs in run.sh"; return 1; }
  TIMER_ARM_KNOWN=()
  timer_job() {
    local job="$1" inc="$work/$1-inc" since="$work/$1-since" options
    rm -rf "$inc"
    timer_arm_inputs "$inc" || { echo "FAIL  $job: timer_arm_inputs failed"; return 1; }
    [ -z "${2:-}" ] || lose "$inc/timer_queue.inc" "$2" || { echo "FAIL  $job: $2 is not in the extracted text once"; return 1; }
    options=("-I$inc" --unwind 4 --unwindsetname __memcpy_impl:0:9)
    touch -d '1 minute ago' "$since"
    cpp_equivalence "$job" ILP32 32 timer_arm "${options[@]}" &&
      reached_undefined "$job" ILP32 32 "$since" TIMER_ARM_KNOWN timer_arm "${options[@]}"
  }
  expect "a real job, as it is (timer-arm)" "" timer_job timer-arm
  expect "a function under test whose warning names only its parameter's class (timer-arm)" \
    'reaches "Resource", which may be toit::TimerEventSource::on_unregister_resource(toit::Locker&, toit::Resource*)' \
    timer_job timer-arm-lost "void TimerEventSource::on_unregister_resource("
  # A small harness, ESBMC's warnings of it and its own list. P's table and
  # typeinfo are objects without a definition; of the functions with a P* the
  # printed name is "P".
  cat > "$work/small.cc" <<'EOF'
struct P { virtual void key(); int value; };
struct D : P { void key() override {} };
void known(P*);
void lost(P*);
void unused(P*, int, int);
void never_called(P* p) { unused(p, 1, 2); }
#ifdef BEHIND
// No symbol leads to this body: the table is elsewhere, the object only declared.
struct B { virtual void key(); virtual void behind(P* p); };
void B::behind(P* p) { lost(p); }
extern B elsewhere;
#endif
#ifdef VIRTUAL
void known(P*, int);
struct S { virtual void key(); virtual bool lost_virtual(P*); };  // Its table is elsewhere.
struct T : public S { bool lost_virtual(P*) override; };          // Too.
#endif
int main() {
  D d;
  d.value = 1;
#ifdef VIRTUAL
  T t;
  S* s = &t;
  known(&d, 1);
  s->lost_virtual(&d);
#else
  known(&d);
#endif
#ifdef BEHIND
  B* b = &elsewhere;
  b->behind(&d);
#endif
#ifdef REACHED
  lost(&d);
#endif
#ifdef NAMED
  if (d.value == 2 && d.value == 3) lost(&d);
#endif
}
EOF
  SMALL_KNOWN=(known)
  local small
  small="$(realpath --relative-to="$ANNOTATED_DIR/../harness" "$work")/small"
  small_job() {
    local job="$1" since="$work/$1-since"
    shift
    touch -d '1 minute ago' "$since"
    cpp_equivalence "$job" ILP32 32 "$small" "$@" &&
      grep -q 'no body for function P#' "$ACXX_WORK/logs/$job-32.log" &&
      reached_undefined "$job" ILP32 32 "$since" SMALL_KNOWN "$small" "$@"
  }
  expect "a known function; beside it objects of its class, and a function with other parameters" "" small_job small-known
  expect "a function reached beside a known one of the same printed name" 'reaches "P", which may be lost(P*)' small_job small-reached -DREACHED
  expect "a function that only a virtual function of a declared object calls, beside a known one" 'reaches "P", which may be lost(P*)' small_job small-behind -DBEHIND
  expect "a virtual function of a class without a table, reached beside a known one" "does not name" small_job small-virtual -DVIRTUAL
  expect "the same function, only on a path that is not taken: nothing tells the two apart" 'reaches "P", which may be lost(P*)' small_job small-named -DNAMED
  # Each program reaches lost(P*) beside known(P*), through a virtual function
  # with a body that no symbol of the compiled program leads to
  # (review-entry-glue, guard-b020bc89d).
  local program text
  while IFS='|' read -r program text; do
    printf 'struct P { int v; }; void known(P*); void lost(P*);\n%s\n' "$text" > "$work/$program.cc"
    small="$(realpath --relative-to="$ANNOTATED_DIR/../harness" "$work")/$program"
    expect "a function that only a virtual function calls: $program" 'reaches "P", which may be lost(P*)' small_job "small-$program"
  done <<'EOF'
virt-out|struct S { virtual void key(); virtual void other(P* p); }; void S::other(P* p) { lost(p); } int main() { P p; S s; S* q = &s; known(&p); q->other(&p); }
ext-object|struct S { virtual void key(); virtual void other(P* p); }; void S::other(P* p) { lost(p); } extern S ext; int main() { P p; S* q = &ext; known(&p); q->other(&p); }
const-init|struct S { virtual void key(); virtual void other(P* p); }; void S::other(P* p) { lost(p); } struct T : S { virtual void key2(); }; static T t; int main() { P p; S* q = &t; known(&p); q->other(&p); }
virt-inline|struct S { virtual void key(); virtual void other(P* p) { lost(p); } }; int main() { P p; S s; S* q = &s; known(&p); q->other(&p); }
EOF
  # A function is always a candidate for the text that ESBMC prints of it: of
  # every kind of signature one, reached in the order of the list.
  cat > "$work/signatures.cc" <<'EOF'
namespace toit {
struct P { int v; }; struct Q { int w; }; enum E { A };
struct M { int m; void f01(P*) const; static void f02(P*, int); void operator()(P*); void operator()(P*, int); };
template <class T> struct L { T* t; };
typedef void (*CB)(void*, P*, int); typedef void (M::*MF)(Q*); typedef int M::*MD;
void f05(const P&, P*); void f06(int, P**, long, const char*); void f07(P*, Q*, P*, int); void f08(P*, E); void f09(void*, P*, CB);
void f10(CB, int); void f11(P*, CB); void f12(P*, void (*)(Q*)); void f13(P*, MF); void f14(P*, MD, int); void f15(MD, P*);
void f16(P*, int, ...); void f17(L<P>*, int); void f18(P*, L<Q>*); void f19(P*, volatile int*, _Complex double, int); void f20(P*, decltype(nullptr), bool);
template <class T> void f21(T*, int); extern "C" void f22(P*); static void f23(P*, int);
namespace { void f24(P*); void f25(P*, int); } namespace other { struct P { int z; }; } void f26(P*, other::P*);
void f27(P*, CB, CB); void f28(void (&)(int), P*, void (*)(int));
}
void cb(int);
using namespace toit;
int main() {
  P p; Q q; M m; L<P> l; L<Q> k; P* pp = &p; volatile int i = 0; other::P o;
  m.f01(&p); M::f02(&p, 1); m(&p); m(&p, 1); f05(p, &p); f06(1, &pp, 1, ""); f07(&p, &q, &p, 1); f08(&p, A); f09(0, &p, 0); f10(0, 1); f11(&p, 0); f12(&p, 0);
  f13(&p, 0); f14(&p, 0, 1); f15(0, &p); f16(&p, 1, 2); f17(&l, 1); f18(&p, &k); f19(&p, &i, 1.0, 1); f20(&p, nullptr, true); f21(&p, 1); f22(&p); f23(&p, 1);
  f24(&p); f25(&p, 1); f26(&p, &o); f27(&p, 0, 0); f28(cb, &p, 0);
}
EOF
  own_texts() {
    local n=0 text name
    cpp_equivalence signatures ILP32 32 "$(realpath --relative-to="$ANNOTATED_DIR/../harness" "$work")/signatures" &&
      undefined_functions 32 "$work/signatures" "$(realpath --relative-to="$ANNOTATED_DIR/../harness" "$work")/signatures" || return 1
    echo known > "$work/known"
    while IFS= read -r text; do
      n=$((n + 1))
      name="$(printf 'f%02d' $n)"
      case $n in 3) name='operator()(toit::P*)' ;; 4) name='operator()(toit::P*, int)' ;; esac
      grep -F -- "$name" "$work/signatures" > "$work/own"
      [ "$(wc -l < "$work/own")" = 1 ] && [ "$(undefined_unknown "${text%%#*}" "$work/own" "$work/known" "$text")" = "$(cat "$work/own")" ] ||
        echo "$name is no candidate for its own text $text"
    done < <(sed -n 's/^.*no body for function \(.*\)$/\1/p' "$ACXX_WORK/logs/signatures-32.log")
    [ $n = 28 ] || echo "$n texts, not 28"
  }
  expect "a function is a candidate for its own text, of 28 signatures" "" own_texts
  printf '%s\n' "toit::Space::size() const" "toit::HeapObject::size(toit::Program*) const" "toit::OS::f(int)" "toit::OS::f(long)" > "$work/functions"
  printf '%s\n' toit::Space::size toit::OS::f > "$work/known"
  # unknown TOKEN [TEXTS]: fails with what may be meant.
  unknown() { local names; names="$(undefined_unknown "$1" "$work/functions" "$work/known" "${2:-}")"; echo "$names"; [ -z "$names" ]; }
  expect "a method lost beside a known one of the same name" "toit::HeapObject::size" unknown size
  expect "an overload lost beside a known one" "toit::OS::f(long)" unknown f
  expect "a name that nothing explains" "does not name" unknown g
  # (As in entry-glue-call-plain/ILP32-esp32 of round 4b.)
  printf '%s\n' "toit::reserve(toit::Process*, int)" "toit::Space::iterate(void*, toit::Process*, void (*)(void*, toit::Process*, int))" > "$work/functions"
  echo toit::reserve > "$work/known"
  expect "a known function, beside one with a function type where the text has an int" "" unknown Process 'Process#I#'
  expect "the same two, and the text of the other" "toit::Space::iterate(" unknown Process 'Process#*Fv(#S0_#S1_#I)#'
  [ -n "${1:-}" ] || rm -rf "$work"
  [ $bad = 0 ] && echo "ok    reached-undefined self-test"
}
# (Not when an area file sources it, also in the self-test: by its absolute path
# $0 is then the name the area files source.)
if [ "${#BASH_SOURCE[@]}" = 1 ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  [ "${1:-}" = --self-test ] || { echo "Usage: reached-undefined.sh --self-test [WORK]" >&2; exit 2; }
  ANNOTATED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  shift
  reached_undefined_self_test "$@"
fi
