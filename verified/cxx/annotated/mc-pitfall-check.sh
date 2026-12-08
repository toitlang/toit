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

# No ESBMC job's input has a shape ESBMC 8.6 translates into another
# program (README, "Known model-checker pitfalls"):
#   lambda  one template (function, member function or class) specialized
#           with two closure types whose clang USRs coincide: the closures
#           of two lambdas written in the same function (lambdas at
#           namespace scope count as one function, a lambda in a lambda's
#           body as written in that lambda's own enclosing function plus
#           its call operator, so the inner lambdas of two sibling lambdas
#           coincide too). ESBMC names a specialization by the USR, which
#           has no discriminator for a closure type ("@Sa"), keeps the
#           first specialization's parameter symbols and types for both,
#           and the second call's closure is converted to the first's type
#           (its captures past the first's size are out of bounds; with
#           other member types, wrong values or a solver crash; a pointer
#           or bounds check left on reports it, else the program is wrong
#           silently).
#   cond    a member access or member call on a conditional expression of
#           class type, `(c ? a : b).f()` or `(c ? a : b).m` (also an
#           overloaded operator applied to one): ESBMC 8.6 applied
#           LinkedFifo::append to a copy (src/linked.h). Write if/else or
#           `(c ? &a : &b)->f()`.
# The closure types a template is specialized with are taken from its
# template arguments (the closure itself, a reference or a pointer to one;
# a closure nested in another template argument, Holder<L>, is caught at
# the inner template Holder, which then collides itself). Instantiations of
# one enclosing function template count as one function (an
# over-approximation: f<int> and f<long> do not collide). Not seen: two
# lambdas of one macro expansion at one location, closures only inside a
# template argument pack (--symbols sees both).
#
# For every model-checker entry of an ESBMC command line (run.sh --list;
# kinds job, finding and mutant: a mutant's tree is its own input), the
# harness is parsed as the entry compiles it (as poly-view-check.sh does:
# its -I and -D options, i686 or x86_64) and clang-query lists the
# specializations, the lambdas with their enclosing functions and the
# conditionals. With --symbols, also ESBMC's own symbol table of every
# distinct job configuration (--symbol-table-only, one at a time): a
# function symbol renamed "@tuN" whose name holds a closure ("@Sa") is a
# collision ESBMC made; the two methods must agree on which jobs have one.
#
# Usage: mc-pitfall-check.sh [--list FILE] [--work DIR] [--jobs N]
#                            [--kinds K1,K2] [--symbols] [--self-test]
#   --list FILE  a run.sh --list output (default: list anew).
#   --kinds      the entry kinds to check (default job,finding,mutant).
# Exit status: 0 when no input has such a shape; 1 otherwise.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
WORK="$ACXX_WORK/mc-pitfall"
LISTING=""
NJOBS="${DEVICE_MC_JOBS:-8}"
KINDS="job,finding,mutant"
SYMBOLS=0
SELF_TEST=0
KNOWN="$ANNOTATED_DIR/mc-pitfall-known.txt"
while [ $# -gt 0 ]; do
  case "$1" in
    --list) shift; LISTING="$1" ;;
    --work) shift; WORK="$1" ;;
    --jobs) shift; NJOBS="$1" ;;
    --kinds) shift; KINDS="$1" ;;
    --symbols) SYMBOLS=1 ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
CLANG_QUERY="${CLANG_QUERY:-clang-query}"
command -v "$CLANG_QUERY" > /dev/null || { echo "FAIL  mc-pitfall: $CLANG_QUERY is not installed (clang-tools)"; exit 1; }
mkdir -p "$WORK" && WORK=$(cd "$WORK" && pwd)
start=$(date +%s)
if [ -z "$LISTING" ]; then
  LISTING="$WORK/jobs.tsv"
  "$ANNOTATED_DIR/run.sh" --list > "$LISTING" 2> "$WORK/list.log" || { echo "FAIL  run.sh --list (see $WORK/list.log)"; exit 1; }
fi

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

# The matchers (one clang-query command each). A specialization with a
# closure type in its template arguments is dumped ("Binding for "spec":",
# its declaration's line with its address and its pattern's location, then
# its template arguments, "|-TemplateArgument type '...(lambda at
# FILE:LINE:COL)...'"); the rest print one note per bound node,
# "FILE:LINE:COL: note: "NAME" binds here", after a "Match #N:" line:
#   lambda+ctx    a lambda and its nearest enclosing function;
#   toplevel      a lambda outside any function;
#   op+opcls      a lambda's call operator and its lambda;
#   cond          a member access or an operator on a class-typed conditional.
cat > "$WORK/matchers.txt" <<'EOF'
set bind-root false
let L cxxRecordDecl(isLambda())
let LQ qualType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(L))))
let LT anyOf(LQ, references(LQ), pointsTo(LQ))
let CTYPE hasType(hasUnqualifiedDesugaredType(recordType()))
let CONDOBJ ignoringParenImpCasts(anyOf(conditionalOperator(CTYPE), binaryConditionalOperator(CTYPE)))
set output dump
match functionDecl(isTemplateInstantiation(), hasAnyTemplateArgument(refersToType(LT))).bind("spec")
match classTemplateSpecializationDecl(hasAnyTemplateArgument(refersToType(LT))).bind("spec")
match classTemplateSpecializationDecl(hasDescendant(functionDecl(isTemplateInstantiation(), hasAnyTemplateArgument(refersToType(LT))))).bind("cls")
set output diag
match lambdaExpr(hasAncestor(functionDecl().bind("ctx"))).bind("lambda")
match lambdaExpr(unless(hasAncestor(functionDecl()))).bind("toplevel")
match cxxMethodDecl(hasOverloadedOperatorName("()"), ofClass(cxxRecordDecl(isLambda()).bind("opcls"))).bind("op")
match memberExpr(hasObjectExpression(CONDOBJ)).bind("cond")
match cxxOperatorCallExpr(hasArgument(0, CONDOBJ)).bind("cond")
EOF

# resolve.awk: the collisions and conditionals of one unit's matches.
# Two specializations of one template collide when their template
# arguments differ but are the same with every closure type replaced by its
# context (what the USR keeps of it). Prints "lambda TEMPLATE CONTEXTS
# LAMBDA1,LAMBDA2,..." per collision, "cond LOCATION" per conditional.
cat > "$WORK/resolve.awk" <<'EOF'
/^Match #/ { flush(); state = ""; next }
/^Binding for "spec":$/ { state = "root"; next }
/^Binding for "cls":$/ { state = "clsroot"; next }
state == "clsroot" { clsargs = ""; state = "cls"; next }
state == "cls" {
  # A class template specialization: its arguments, then its members.
  if ($0 ~ /^[|`]-TemplateArgument /) { a = $0; sub(/^[| `]*-TemplateArgument /, "", a); clsargs = clsargs "\t" a; next }
  if (match($0, /(CXXMethod|CXXConstructor|CXXConversion|CXXDestructor|Function)Decl 0x[0-9a-f]+/)) { a = substr($0, RSTART, RLENGTH); sub(/^.* /, "", a); owner[a] = clsargs }
  next
}
state == "root" {
  # "FunctionDecl 0xADDR <FILE:LINE:COL, ...> ...": the pattern's location.
  t = $0; sub(/^[^<]*</, "", t); sub(/[,>].*$/, "", t)
  cur = $2; tmpl[cur] = t; args[cur] = ""; state = "args"; pack = 0; next
}
state == "args" {
  if ($0 ~ /^[|`]-TemplateArgument /) { pack = ($0 ~ /^[|`]-TemplateArgument pack/); add_arg($0); next }
  if (pack && $0 ~ /^[| ] [|`]-TemplateArgument /) { add_arg($0); next }
  if ($0 ~ /^[|`]-/) pack = 0
  next
}
/ note: "[a-z]*" binds here$/ {
  loc = $1; sub(/:$/, "", loc); name = $3; gsub(/"/, "", name); b[name] = loc; next
}
function add_arg(line,   a) { a = line; sub(/^[| `]*-TemplateArgument /, "", a); args[cur] = args[cur] "\t" a }
function flush() {
  if ("lambda" in b) ctx[b["lambda"]] = b["ctx"]
  if ("toplevel" in b) ctx[b["toplevel"]] = "<namespace-scope>"
  if ("op" in b) opcls[b["op"]] = b["opcls"]
  if ("cond" in b) cond[b["cond"]] = 1
  delete b
}
# The context of a lambda as its USR names it: its enclosing function, or
# for a lambda in a lambda, the outer lambda's context and "operator()".
function ctx_of(l, depth,   c) {
  c = (l in ctx) ? ctx[l] : "<unknown>"
  if ((c in opcls) && depth < 20) return ctx_of(opcls[c], depth + 1) "/operator()"
  return c
}
# The arguments with every "(lambda at LOC)" replaced by its context; the
# lambdas' locations go to LAMS, their contexts to CTXS.
function normalize(s,   out, l, c) {
  out = ""
  while (match(s, /\(lambda at [^)]*\)/)) {
    l = substr(s, RSTART + 11, RLENGTH - 12); c = ctx_of(l, 0)
    LAMS = LAMS "," l; CTXS = CTXS ";" c
    out = out substr(s, 1, RSTART - 1) "(lambda in " c ")"; s = substr(s, RSTART + RLENGTH)
  }
  return out s
}
END {
  flush()
  for (a in tmpl) {
    LAMS = ""; CTXS = ""
    # (A member of a class template specialization: the class's arguments too.)
    raw = owner[a] "\t|" args[a]
    g = tmpl[a] SUBSEP normalize(raw)
    if ((g SUBSEP raw) in seen) continue
    seen[g SUBSEP raw] = 1; n[g]++; lams[g] = lams[g] LAMS; ctxs[g] = CTXS
  }
  for (g in n) if (n[g] >= 2) {
    split(g, p, SUBSEP)
    print "lambda", p[1], uniq(substr(ctxs[g], 2), ";"), uniq(substr(lams[g], 2), ","), fn_names(uniq(substr(ctxs[g], 2), ";"))
  }
  for (c in cond) print "cond", c
}
# The names of the functions at the contexts' locations (the identifier
# before the first parenthesis of the declaration's first line), ";"-separated.
function fn_names(ctxs,   k, x, i, r, f, n, line, j, name) {
  k = split(ctxs, x, ";"); r = ""
  for (i = 1; i <= k; i++) {
    name = x[i]
    if (match(x[i], /^.*:[0-9]+:[0-9]+/)) {
      f = substr(x[i], 1, RLENGTH); sub(/:[0-9]+:[0-9]+$/, "", f)
      n = substr(x[i], 1, RLENGTH); sub(/:[0-9]+$/, "", n); sub(/^.*:/, "", n)
      j = 0; name = "<unknown>"
      while ((getline line < f) > 0) if (++j == n + 0) { if (match(line, /[A-Za-z_~][A-Za-z0-9_:~]*\(/)) name = substr(line, RSTART, RLENGTH - 1); break }
      close(f)
      if (x[i] ~ /\/operator\(\)/) name = name "/operator()"
    }
    r = r (r == "" ? "" : ";") name
  }
  return r
}
# The distinct items of a SEP-separated list, sorted.
function uniq(s, sep,   k, x, i, j, m, t, r, u, y) {
  k = split(s, x, sep); m = 0
  for (i = 1; i <= k; i++) if (!(x[i] in u)) { u[x[i]] = 1; y[++m] = x[i] }
  for (i = 2; i <= m; i++) { t = y[i]; for (j = i - 1; j >= 1 && y[j] > t; j--) y[j + 1] = y[j]; y[j + 1] = t }
  r = ""
  for (i = 1; i <= m; i++) r = r (r == "" ? "" : sep) y[i]
  return r
}
EOF

# The words of an ESBMC command line that make its input (the unit as the
# front end sees it): the harness, -I, -D, -W, -f, the word width.
frontend_key() {
  awk -F'\t' -v kinds=",$KINDS," '$4 ~ /\/esbmc / && index(kinds, "," $3 ",") {
    n = split($4, w, " "); key = ""
    for (i = 2; i <= n; i++) if (w[i] ~ /^(-I|-D|-W|-f|--32$|--64$|\.\.\/harness\/)/) key = key " " w[i]
    if (!(key in seen)) { seen[key] = 1; print $1 "\t" $4 } }' "$1"
}

# query NAME COMMAND OUT: OUT gets the unit's resolved lines, or "error".
query() {
  local name="$1" cmdline="$2" out="$3" w words=() jargs=() harness="" target=--target=i686-linux-gnu lang=c++ std=-std=c++11
  eval "words=($cmdline)"
  for w in "${words[@]:1}"; do
    case "$w" in
      -DMBEDTLS_CONFIG_FILE=*) ;;
      -I*|-D*|-Wp,*|-funsigned-char) jargs+=("$w") ;;
      --64) target=--target=x86_64-linux-gnu ;;
      ../harness/*) harness="$ANNOTATED_DIR/$w" ;;
    esac
  done
  [ -n "$harness" ] || { : > "$out"; return 0; }
  [[ "$harness" == *.c ]] && { : > "$out"; return 0; }  # C has neither lambdas nor classes
  local mbed="-DMBEDTLS_CONFIG_FILE=\"$REPO_ROOT/mbedtls/include/toit_config.h\""
  # (As poly-view-check.sh: a second attempt with stdlib.h included first,
  # for a harness that renames malloc or free by a macro.)
  local pre attempt=0
  for pre in "" stdlib.h; do
    attempt=$((attempt + 1))
    local preinclude=()
    [ -n "$pre" ] && preinclude=(-include "$pre")
    if (cd "$ANNOTATED_DIR" && "$CLANG_QUERY" -f "$WORK/matchers.txt" "$harness" -- \
          "${preinclude[@]}" -include "$WORK/esbmc_intrinsics.h" -x "$lang" "$std" -w -fno-exceptions -fno-rtti "$target" \
          "${jargs[@]}" "$mbed") > "$out.raw" 2> "$out.err" && ! grep -qE ' (fatal )?error: ' "$out.err"; then
      break
    fi
    if [ $attempt = 2 ]; then
      echo "error $name" > "$out"
      return 0
    fi
  done
  awk -f "$WORK/resolve.awk" "$out.raw" | sort > "$out"
  rm -f "$out.raw"
}
export -f query
export WORK ANNOTATED_DIR REPO_ROOT CLANG_QUERY

# A location relative to the repository, a mutant's or variant's copy of
# src/ shown as src/ (the entry names the copy).
relative() {
  sed -E "s#$ACXX_WORK/[^ ,]*/(mutant-src|variant-src)/[^/ ,]*/src/#src/#g; s#$ANNOTATED_DIR/\\.\\./harness/#verified/cxx/harness/#g; s#$REPO_ROOT/##g"
}

# check LISTING OUT: the pitfalls in the entries of LISTING (one parse per
# distinct input); OUT gets "KIND WHERE... ENTRY" lines. Returns 1 if an
# input does not parse or has a pitfall.
check() {
  local listing="$1" out="$2" d="$WORK/units-$(basename "$2" .txt)" status=0
  rm -rf "$d"
  mkdir -p "$d"
  frontend_key "$listing" > "$d/units.tsv"
  awk -F'\t' '{ print NR "\t" $1 "\t" $2 }' "$d/units.tsv" |
    xargs -d '\n' -P "$NJOBS" -I{} bash -c 'IFS=$'"'"'\t'"'"' read -r i n c <<< "$1"; query "$n" "$c" "'"$d"'/$i.txt"; sed -i "s|\$| $n|" "'"$d"'/$i.txt"' _ {}
  : > "$out"
  local f nerr=0
  for f in "$d"/*.txt; do
    if grep -q '^error ' "$f"; then
      nerr=$((nerr + 1))
      [ $nerr -le 5 ] && echo "FAIL  mc-pitfall: the input of $(awk '{ print $2; exit }' "$f") does not parse for clang-query (see $f.err)"
      status=1
      continue
    fi
    cat "$f" >> "$out"
  done
  [ $nerr -gt 5 ] && echo "FAIL  mc-pitfall: $nerr inputs in all do not parse for clang-query"
  relative < "$out" | sort -u -o "$out"
  # The collisions mc-pitfall-known.txt lists (by the colliding lambdas'
  # function and the template's file) are notes; an entry that matches no
  # collision is stale.
  local notes
  : > "$out.known"
  notes=$(awk -v known="$KNOWN" -v out="$out.known" '
    BEGIN { while ((getline l < known) > 0) if (l !~ /^#/ && l ~ /[^ ]/) { split(l, w, " "); r = l; sub(/^[^ ]+ +[^ ]+ +/, "", r); reason[w[1] " " w[2]] = r } }
    # (Any of the colliding lambdas'"'"' functions: a collision through a
    # template with a lambda of its own names that template too.)
    $1 == "lambda" { f = $2; sub(/:[0-9]+:[0-9]+$/, "", f); m = split($5, fns, ";"); hit = ""
                     for (i = 1; i <= m; i++) if ((fns[i] " " f) in reason) hit = fns[i] " " f
                     if (hit != "") { if (!(hit in used)) print "note  mc-pitfall: known collision in " hit ": " reason[hit]; used[hit] = 1; next } }
    { print > out }
    END { for (k in reason) if (!(k in used)) print "FAIL  mc-pitfall: mc-pitfall-known.txt: " k " matches no collision (stale: remove the entry)" }' "$out")
  [ -n "$notes" ] && printf '%s\n' "$notes"
  grep -q '^FAIL' <<< "$notes" && status=1
  local nlambda ncond
  nlambda=$(grep -c '^lambda ' "$out.known")
  ncond=$(grep -c '^cond ' "$out.known")
  if [ "$nlambda" -gt 0 ]; then
    echo "FAIL  mc-pitfall: a template is specialized with two lambdas of one function (ESBMC 8.6 checks another program; README, \"Known model-checker pitfalls\"):"
    awk '$1 == "lambda" { k = $2 " " $3 " " $4 " " $5; if (!(k in s)) { s[k] = 1; order[++n] = k }; jobs[k] = jobs[k] " " $6; c[k]++ }
         END { for (i = 1; i <= n; i++) { split(order[i], p, " "); split(jobs[order[i]], j, " ")
               printf "  template at %s, lambdas %s (in %s, %s): %d entries, e.g. %s\n", p[1], p[3], p[4], p[2], c[order[i]], j[1] } }' "$out.known"
    status=1
  fi
  if [ "$ncond" -gt 0 ]; then
    echo "FAIL  mc-pitfall: a member access on a conditional expression of class type (ESBMC 8.6 may act on a copy; README, \"Known model-checker pitfalls\"):"
    awk '$1 == "cond" { if (!($2 in s)) { s[$2] = 1; order[++n] = $2 }; c[$2]++; if (!($2 in j)) j[$2] = $3 }
         END { for (i = 1; i <= n; i++) printf "  at %s: %d entries, e.g. %s\n", order[i], c[order[i]], j[order[i]] }' "$out.known"
    status=1
  fi
  echo "mc-pitfall: $(wc -l < "$d/units.tsv") distinct ESBMC inputs parsed ($KINDS), $nlambda lambda collisions, $ncond conditional member accesses (entry lines)"
  return $status
}

# symbols LISTING OUT: ESBMC's own collisions, one front end at a time.
symbols() {
  local listing="$1" out="$2" d="$WORK/symbols" name cmdline w words keep i
  mkdir -p "$d"
  : > "$out"
  KINDS=job,finding frontend_key "$listing" > "$d/units.tsv"
  i=0
  while IFS=$'\t' read -r name cmdline; do
    i=$((i + 1))
    eval "words=($cmdline)"
    keep=("${words[0]}")
    for w in "${words[@]:1}"; do
      case "$w" in
        -I*|-D*|-Wp,*|-f*|--32|--64|../harness/*) keep+=("$w") ;;
      esac
    done
    (cd "$ANNOTATED_DIR" && ulimit -v $((8 * 1024 * 1024)) && "${keep[@]}" --std c++11 --symbol-table-only) > "$d/$i.txt" 2>&1
    sed -n 's/^Symbol\.*: \(.*@Sa.*@tu[0-9][0-9]*\)$/\1/p' "$d/$i.txt" | sed "s|\$| $name|" >> "$out"
    grep -q '^Symbol\.' "$d/$i.txt" || echo "front-end-error $name" >> "$out"
    rm -f "$d/$i.txt"
  done < "$d/units.tsv"
}

check "$LISTING" "$WORK/pitfalls.txt"
status=$?
if [ $SYMBOLS = 1 ]; then
  symbols "$LISTING" "$WORK/symbols.txt"
  # The jobs with a collision by either method must be the same jobs.
  awk '$1 == "lambda" { print $6 }' "$WORK/pitfalls.txt" | sort -u > "$WORK/jobs-clang.txt"
  awk '$1 != "front-end-error" { print $NF }' "$WORK/symbols.txt" | sort -u > "$WORK/jobs-esbmc.txt"
  grep '^front-end-error' "$WORK/symbols.txt" | sed 's/^front-end-error /FAIL  mc-pitfall --symbols: no symbol table from ESBMC for /'
  comm -13 "$WORK/jobs-clang.txt" "$WORK/jobs-esbmc.txt" | sed 's/^/FAIL  mc-pitfall --symbols: ESBMC renamed a closure specialization the clang query does not report, in job /'
  echo "mc-pitfall --symbols: $(wc -l < "$WORK/jobs-esbmc.txt") jobs with a renamed closure specialization in ESBMC's symbol table, $(wc -l < "$WORK/jobs-clang.txt") with a collision by the clang query ($WORK/symbols.txt)"
  if [ -n "$(comm -13 "$WORK/jobs-clang.txt" "$WORK/jobs-esbmc.txt")" ] || grep -q '^front-end-error' "$WORK/symbols.txt"; then status=1; fi
fi
echo "mc-pitfall: $(( $(date +%s) - start )) s"
[ $status = 0 ] && echo "ok    mc-pitfall: no ESBMC input specializes a template with two lambdas of one function or accesses a member of a class-typed conditional"
[ $SELF_TEST = 1 ] || exit $status

# --- Self-test: each pitfall planted in a harness must be reported; the
# shapes ESBMC gets right must not be. The harnesses are planted in
# verified/cxx/harness/ for the run (removed afterwards), with the flags of
# a job whose harness includes the VM's lists (timer-init/ILP32).
selftest_failures=0
base=$(awk -F'\t' '$1 == "timer-init/ILP32" { print $4 }' "$LISTING")
[ -n "$base" ] || { echo "self-test FAIL  mc-pitfall: no job timer-init/ILP32 in the listing"; exit 1; }
plant="$ANNOTATED_DIR/../harness/mc_pitfall_selftest_$$.cc"
trap 'rm -f "$plant"' EXIT
st() {
  local label="$1" body="$2" expect="$3" known="${4:-/dev/null}" out
  {
    echo '// Generated by mc-pitfall-check.sh --self-test: removed after the run.'
    echo '#include "prelude.h"'
    echo '#include "linked.h"'
    echo 'using namespace toit;'
    echo 'class Node;'
    echo 'typedef LinkedFifo<Node> NodeFifo;'
    echo 'class Node : public NodeFifo::Element {};'
    echo 'template <typename P> static void call(P p) { p(0); }'
    echo 'template <typename P> static void call2(P p) { p(0); }'
    echo 'template <typename P> static void call_ref(const P& p) { p(0); }'
    echo 'template <typename P> struct Holder { P p; void run() { p(0); } };'
    echo 'template <typename P> static Holder<P> hold(P p) { Holder<P> h = {p}; return h; }'
    echo 'struct Obj { int* y; void operator()(int) const { *y = 2; } };'
    printf '%s\n' "$body"
    echo 'int main() { return 0; }'
  } > "$plant"
  printf 'self-test/ILP32\tfast\tjob\t%s\n' "${base/..\/harness\/timer_init.cc/../harness/$(basename "$plant")}" > "$WORK/self-test-$label.list"
  out="$(KINDS=job KNOWN="$known" check "$WORK/self-test-$label.list" "$WORK/self-test-$label.txt" 2>&1)"
  local result=$?
  if [[ "$expect" == ok:* ]]; then
    # Must pass, with this line in the output.
    if [ $result = 0 ] && grep -qE "${expect#ok:}" <<< "$out"; then echo "self-test ok    mc-pitfall-$label: $(grep -m1 -E "${expect#ok:}" <<< "$out" | cut -c1-140)"; else
      echo "self-test FAIL  mc-pitfall-$label: expected a pass with /${expect#ok:}/:"; printf '%s\n' "$out" | head -5; selftest_failures=$((selftest_failures + 1)); fi
  elif [ -z "$expect" ]; then
    if [ $result = 0 ]; then echo "self-test ok    mc-pitfall-$label: not reported"; else
      echo "self-test FAIL  mc-pitfall-$label: reported:"; printf '%s\n' "$out" | head -5; selftest_failures=$((selftest_failures + 1)); fi
  elif [ $result -ne 0 ] && grep -qE "$expect" <<< "$out"; then
    echo "self-test ok    mc-pitfall-$label: $(grep -m1 -E "$expect" <<< "$out" | sed 's/^ *//' | cut -c1-140)"
  else
    echo "self-test FAIL  mc-pitfall-$label: not reported (expected /$expect/):"; printf '%s\n' "$out" | head -5
    selftest_failures=$((selftest_failures + 1))
  fi
}
# The colliding shapes (cases.cc of the audit's notes).
st same-function 'void f(int& x, int& y) { call([&](int) { x = 1; }); call([&](int) { y = 2; }); }' '^  template at .*lambdas .*,.* \(in '
st member-template 'void f(NodeFifo& l, int& x, int& y) { l.remove_wherever([&](Node*) { return x == 1; }); l.remove_wherever([&](Node*) { return y == 2; }); }' '^  template at src/linked.h'
st blocks 'void f(int& x, int& y) { { call([&](int) { x = 1; }); } { call([&](int) { y = 2; }); } }' '^  template at '
st by-reference 'void f(int& x, int& y) { auto a = [&](int) { x = 1; }; auto b = [&](int) { y = 2; }; call_ref(a); call_ref(b); }' '^  template at '
st class-template 'void f(int& x, int& y) { auto a = hold([&](int) { x = 1; }); auto b = hold([&](int) { y = 2; }); a.run(); b.run(); }' '^  template at '
st siblings 'void f(int& x, int& y) { call([&](int) { call([&](int) { x = 1; }); }); call2([&](int) { call([&](int) { y = 2; }); }); }' '/operator\(\)\): '
st namespace-scope 'static int gx, gy; static auto ga = [](int) { gx = 1; }; static auto gb = [](int) { gy = 2; }; void f() { call(ga); call(gb); }' 'in <namespace-scope>'
st constructor 'struct E { int x = 0, y = 0; E() { call([&](int) { x = 1; }); call([&](int) { y = 2; }); } }; void f() { E e; (void)e; }' '^  template at '
st conditional 'void f(NodeFifo& a, NodeFifo& b, Node* n, bool c) { (c ? a : b).append(n); }' '^  at verified/cxx/harness/mc_pitfall_selftest_[0-9]*\.cc:[0-9]+'
st conditional-member 'struct S { int n; }; void f(S& a, S& b, bool c) { (c ? a : b).n = 5; }' '^  at verified/cxx/harness/'
# The shapes ESBMC gets right.
st two-functions 'void f(int& x) { call([&](int) { x = 1; }); } void g(int& y) { call([&](int) { y = 2; }); }' ''
st two-templates 'void f(int& x, int& y) { call([&](int) { x = 1; }); call2([&](int) { y = 2; }); }' ''
st function-object 'void f(int& x, int& y) { call([&](int) { x = 1; }); Obj o = {&y}; call(o); }' ''
st nested 'void f(int& x, int& y) { call([&](int) { x = 1; call([&](int) { y = 2; }); }); }' ''
st one-lambda-twice 'void f(int& x) { auto a = [&](int) { x = 1; }; call(a); call(a); }' ''
st pointer-conditional 'void f(NodeFifo& a, NodeFifo& b, Node* n, bool c) { (c ? &a : &b)->append(n); NodeFifo& r = c ? a : b; r.append(n); }' ''
# A member template of one class template specialization collides; of two
# (std::function<A> and std::function<B> built from lambdas) it does not.
st class-member-template 'template <typename T> struct Fn { template <typename F> Fn(F) {} }; void f() { Fn<int> a([&](int) {}); Fn<int> b([&](long) {}); }' '^  template at '
st two-class-specializations 'template <typename T> struct Fn { template <typename F> Fn(F) {} }; void f() { Fn<int> a([&](int) {}); Fn<long> b([&](long) {}); }' ''
# mc-pitfall-known.txt: a listed collision is a note; an entry that matches
# none fails.
printf 'f verified/cxx/harness/%s self-test entry\n' "$(basename "$plant")" > "$WORK/known-self-test.txt"
st known 'void f(int& x, int& y) { call([&](int) { x = 1; }); call([&](int) { y = 2; }); }' 'ok:^note  mc-pitfall: known collision in f verified/cxx/harness/' "$WORK/known-self-test.txt"
st known-stale 'void g(int& x) { call([&](int) { x = 1; }); }' 'matches no collision \(stale' "$WORK/known-self-test.txt"
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  mc-pitfall self-test: $selftest_failures"
  exit 1
fi
exit $status
