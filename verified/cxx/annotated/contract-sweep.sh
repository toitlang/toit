#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# Looks for assumed contracts that contradict themselves or what their
# callers hold: after a call of such a function VeriFast proves anything.
# For every C function and lemma that a generated unit only declares (its
# contract is assumed there; many are proved in another unit), three kinds of
# probes, each a copy of the unit in which `false` is asserted:
#
#   bare   from the contract's own requires clause: before the call (`pre`: is
#          the precondition satisfiable?) and after it (`post`).
#   sites  in the rendered callers: after each call, in the state the caller
#          really has there. Where the contract tells `result == 0` from
#          other results and the caller keeps it in a variable, also under
#          each of the two alone (`null`, `made`): a contradiction on one
#          would else be hidden by the other. (`dead`: `false` holds before
#          the call already: the caller's requires excludes the branch.)
#   held   from the requires clause AND what a receive path holds: a heap
#          with an external string or byte array over a lent block, the
#          object being any of the function's pointer arguments; the object
#          is opened before or after the call, and after it the overlaps are
#          tried ( the block with the object's bytes, the
#          object's bytes twice, the header twice). A plain `false` does not
#          see such a contradiction, because chunks have to be opened first.
#          It is the class of the contract HeapObject::
#          clear_has_active_finalizer had until 2026-12-23. (`vacuous`: the
#          contract's own requires excludes such an object; `no-overlap`: the
#          call went through; `other`: it could not be made from there.)
#
# A probe VeriFast ACCEPTS is a finding unless contract-sweep.txt says why it
# is meant, or the contract itself says `requires false` or `ensures false`.
# What the sweep cannot see: a contradiction that needs other ghost steps, or
# facts a caller has on one path only (a site is refused as soon as one path
# is). It is a search, not a proof of consistency.
#
# Usage: contract-sweep.sh [--target LP64|ILP32] [--jobs N] [--log FILE]
#                          [--kinds bare,sites,held]
#                          [--functions REGEX] [UNIT.gen.c]...
#        contract-sweep.sh --self-test
# LOG: one line per probe: verdict, kind, unit, function, place, message.
# --self-test: the old contract (its call sites' state included) must be
# found by `held`, a contradictory postcondition by `bare` and by `sites`.
# LOG is $ACXX_WORK/sweep/TARGET.log by default. ILP32 needs run.sh's rendering
# ($ACXX_WORK/gen/ilp32). Exit status 0: no finding.

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./env.sh
target=LP64 jobs=8 log="" kinds=bare,sites,held functions=. selftest=0 units=()
while [ $# -gt 0 ]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    --jobs) jobs="$2"; shift 2 ;;
    --log) log="$2"; shift 2 ;;
    --kinds) kinds="$2"; shift 2 ;;
    --functions) functions="$2"; shift 2 ;;
    --self-test) selftest=1; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) units+=("$1"); shift ;;
  esac
done
mkdir -p "$ACXX_WORK/sweep"
[ -n "$log" ] || log="$ACXX_WORK/sweep/$target$([ $selftest = 1 ] && echo -selftest).log"
work="$(mktemp -d "$ACXX_WORK/sweep/run.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/tree" "$work/jobs"
from=.
[ "$target" = LP64 ] || from="$ACXX_WORK/gen/ilp32"
[ -d "$from/model" ] || { echo "no rendering in $from: run run.sh first" >&2; exit 2; }
(cd "$from" && find . -mindepth 2 -maxdepth 2 \( -name '*.h' -o -name '*.gh' -o -name '*.c' \) -print0 | tar --null -cf - -T -) | tar -xf - -C "$work/tree"
# (The hand-written headers are the same for both targets.)
(cd . && find . -mindepth 2 -maxdepth 2 \( -name '*.h' -o -name '*.gh' \) ! -name '*.gen.*' -print0 | tar --null -cf - -T -) | tar -xf - -C "$work/tree" --skip-old-files

if [ $selftest = 1 ]; then
  cat > "$work/tree/decoder/selftest.gen.c" <<'E'
#include <string.h>
#include "external_blocks.h"
// The contract of before 2026-12-23.
void old_clear(HeapObject *self);
//@ requires lends_block(self, ?p, ?l, ?str) &*& header(self, ?hw);
//@ ensures msg_block(p, l, str) &*& header(self, hw);
int bad_post(int x);
//@ requires 0 <= x;
//@ ensures result > x &*& result < 0;
int good_post(int x);
//@ requires 0 <= x;
//@ ensures result >= x;
int caller(int x)
//@ requires 0 <= x;
//@ ensures true;
{
  if (x < 0) {
    int d = bad_post(0);
  }
  int a = good_post(x);
  int b = bad_post(x);
  return a;
}
E
  units=(decoder/selftest.gen.c)
  functions='^(old_clear|bad_post|good_post)$'
fi
[ ${#units[@]} -gt 0 ] || while IFS= read -r f; do units+=("${f#./}"); done < <(find . -mindepth 2 -maxdepth 2 -name '*.gen.c' ! -path './tests/*' -printf '%s %p\n' | sort -n | cut -d' ' -f2)
# (The small units first: a contract several units share is probed in the first.)

cat > "$work/gen.pl" <<'E'
use strict; use warnings; use File::Basename;
my ($out, $kinds, $functions, @units) = @ARGV;
my %kinds = map { $_ => 1 } split /,/, $kinds;
my ($job, %seen, %count) = (0);
sub slurp { my $f = shift; local $/; open my $h, '<', $f or return; my $t = <$h>; return $t }
sub closure { my ($f, $s, $l) = @_; return if exists $s->{$f}; my $t = slurp($f); return unless defined $t;
  $s->{$f} = $t; push @$l, $f; my $d = dirname($f);
  while ($t =~ /#include ["<]([^">]+)[">]/g) { my $p = "$d/$1"; 1 while $p =~ s{[^/]+/\.\./}{}; $p =~ s{^\./}{}; closure($p, $s, $l) } }
# Comments, annotations and literals blanked, newlines and offsets kept.
sub blank { my $t = shift; $t =~ s{(//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|^\#[^\n]*)}{ (my $x = $1) =~ s/[^\n]/ /g; $x }gmse; return $t }
# Top-level conjuncts of an assertion.
sub conjuncts { my $t = shift; my ($d, @r, $c) = (0, ()); $c = '';
  for my $x (split /(&\*&|[()\[\]{}])/, $t) { if ($x =~ /^[(\[{]$/) { $d++ } elsif ($x =~ /^[)\]}]$/) { $d-- }
    if ($d == 0 && $x eq '&*&') { push @r, $c; $c = '' } else { $c .= $x } } push @r, $c; s/^\s+|\s+$//g for @r; return @r }
sub emit { my ($kind, $unit, $fn, $place, $text, $line, $control) = @_; $job++; my $n = sprintf('%06d', $job);
  (my $b = basename($unit)) =~ s/\.gen\.c$//; my $f = dirname($unit) . "/sweep_${b}_$n.c";
  open my $h, '>', $f or die $f; print $h $text; close $h;
  open $h, '>', "$out/$n" or die; print $h join("\t", $f, $line, $kind, $unit, $fn, $place, $control // ''), "\n"; close $h; $count{$kind}++ }
for my $unit (@units) {
  my (%s, @l); closure($unit, \%s, \@l); my $text = $s{$unit}; my $blank = blank($text); my $lines = ($text =~ tr/\n//);
  $text .= "\n" and $lines++ if $text !~ /\n\z/;
  my %bodies; for my $f (@l) { my $b = $s{$f};
    while ($b =~ /\b(\w+)(?:<[\w, ]+>)?\([^;{}()]*(?:\([^;{}()]*\)[^;{}()]*)*\)[ \t]*\n(?:\s*(?:\/\/[^\n]*\n|\/\*\@.*?\@\*\/[ \t]*\n|(?:requires|ensures)\b[^;]*;[^\n]*\n|nonghost[^\n]*\n))+\s*\{/gs) { $bodies{$1} = 1 } }
  my %decl;
  for my $f (@l) { my $b = $s{$f};
    while ($b =~ /^((?:lemma(?:_auto)?(?:\([^\n]*?\))?\s+)?)([A-Za-z_][\w \*]*?[ \*]+)(\w+)(<[\w, ]+>)?\(((?:[^;{}()]|\([^;{}()]*\))*)\)\s*;[ \t]*\n((?:\s*(?:\/\/\@[^\n]*\n|\/\*\@.*?\@\*\/[ \t]*\n|(?:requires|ensures)\b[^;]*;[^\n]*\n))+)/gms) {
      my ($lemma, $ret, $name, $tp, $params, $con) = ($1, $2, $3, $4 // '', $5, $6);
      next if $ret =~ /^\s*(?:typedef|return|predicate|fixpoint|predicate_ctor)\b/ || $bodies{$name} || $decl{$name};
      $con =~ s{//\@|/\*\@|\@\*/}{ }g; my ($req, $ens) = $con =~ /requires\b(.*?);\s*(?:\/\/[^\n]*\n\s*)?ensures\b(.*?);/s or next;
      s/\/\/[^\n]*//g, s/\s+/ /g, s/^ | $//g for $req, $ens; $params =~ s/\s+/ /g; $ret =~ s/\s+$//;
      my (@names, @ptrs, $d, $cur); $d = 0; $cur = '';
      for my $x (split /([(),<>])/, $params) { $d++ if $x eq '(' || $x eq '<'; $d-- if $x eq ')' || $x eq '>'; if ($x eq ',' && !$d) { push @names, $cur; $cur = '' } else { $cur .= $x } } push @names, $cur if $cur =~ /\S/ && $cur !~ /^\s*void\s*$/;
      my @typed = grep { !/^\s*\.\.\.\s*$/ } @names; my @args; for (@typed) { /(\w+)\s*(?:\[\])?\s*$/ or next; push @args, $1; my $a = $1; push @ptrs, $a if /\*\s*\w+\s*$/ && !/\*\s*\*/ && !/\b(?:char|uint8|int|word|uword)\b/ }
      $decl{$name} = { file => $f, lemma => ($lemma ? 1 : 0), ret => $ret, tp => $tp, params => join(', ', @typed) || ($lemma ? '' : 'void'), args => join(', ', @args), ptrs => \@ptrs, req => $req, ens => $ens } } }
  delete $decl{$_} for grep { !/$functions/ } keys %decl;
  # The `held` state in this unit: a unit that does not know the block's
  # predicates has no contract that could give one.
  my ($lends, $block) = map { my $p = $_; scalar grep { $s{$_} =~ /^predicate $p\(/m } @l } 'lends_block', 'msg_block';
  my $over = $main::over; $over =~ s/^lemma void sweep_block.*?\}\n//ms unless $block;
  for my $name (sort keys %decl) { my $c = $decl{$name}; next if $seen{"$c->{file}|$name"}++;
    my $call = "$name($c->{args});"; my $line = $lines + 1;
    my $meant = $c->{req} =~ /^false$/ ? 'requires false' : $c->{ens} =~ /(?:^|&\*& )false$/ ? 'ensures false' : '';
    if ($kinds{bare}) { for my $k ('pre', 'post') { next if $k eq 'post' && $meant eq 'requires false';
      my $b = $c->{lemma} ? "/*@ lemma void sweep_probe$c->{tp}($c->{params}) requires $c->{req}; ensures true; {" . ($k eq 'post' ? " $call" : '') . " assert false; } @*/\n"
        : "void sweep_probe($c->{params}) /*@ requires $c->{req}; @*/ /*@ ensures true; @*/ {" . ($k eq 'post' ? " $call" : '') . " /*@ assert false; @*/ }\n";
      emit("bare-$k", $unit, $name, $c->{file} . ($meant ? " [$meant]" : ''), $text . $b, $line) } }
    if ($kinds{held} && !$c->{lemma} && $meant eq '' && @{$c->{ptrs}} && grep { m{model/objects} } @l) {
      for my $o (@{$c->{ptrs}}) { my @rest = grep { !/^(?:\[[^\]]*\])?(?:heap|header|lends_block)\(/ } conjuncts($c->{req}); my $rest = join(' &*& ', @rest);
        # What the dropped conjuncts named.
        for my $q (conjuncts($c->{req})) { if ($q =~ /^(?:\[\?(\w+)\])?header\(\s*\w+\s*,\s*\?(\w+)\)/) { my ($v, $fr) = ($2, $1); $rest =~ s/\b$v\b/o_hw(sw_H($o))/g }
          if ($q =~ /^(?:\[\?\w+\])?heap\(\s*\?(\w+)\s*,\s*\?(\w+)\)/) { my ($a, $h) = ($1, $2); $rest =~ s/\b$a\b/sw_objs/g; $rest =~ s/\b$h\b/sw_H/g }
          if ($q =~ /^lends_block\(\s*\w+\s*,\s*\?(\w+)\s*,\s*\?(\w+)\s*,\s*\?(\w+)\)/) { my ($p, $l, $t) = ($1, $2, $3); $rest =~ s/\b$p\b/blob_base(sw_H, $o)/g; $rest =~ s/\b$l\b/blob_len(sw_H, $o)/g } }
        for my $str ('true', 'false') { my $tag = $str eq 'true' ? 'STRING_TAG' : 'BYTE_ARRAY_TAG';
          my $state = "heap(?sw_objs, ?sw_H) &*& mem((void *)$o, sw_objs) == true &*& ro_obj($o) == false &*& has_tag(sw_H, $o, $tag) == true &*& is_external(sw_H, $o) == true &*& 0 < blob_len(sw_H, $o)" . ($lends ? " &*& lends_block($o, blob_base(sw_H, $o), blob_len(sw_H, $o), $str)" : '') . ($rest ne '' ? " &*& $rest" : '');
          my $open = $str eq 'true' ? "string_open($o); open string_body($o, _, _);" : "byte_array_open($o); open byte_array_body($o, _, _);";
          $state .= ' &*& blob_ok(sw_H, ' . $o . ', STRINGS_OR_BYTE_ARRAYS) == true' if $str eq 'false';
          for my $when ('before', 'after') { my $i = 0; for my $try ("sweep_block(blob_base(sw_H, $o));", "sweep_bytes(blob_base(sw_H, $o));", "sweep_header($o);") { $i++; next if $i == 1 && !$block;
            my $b = "void sweep_probe($c->{params}) /*@ requires $state; @*/ /*@ ensures true; @*/ {" . ($when eq 'before' ? " /*@ { $open } @*/" : '') . " $call /*@ { " . ($when eq 'after' ? "$open " : '') . "$try assert false; } @*/ }\n";
            emit('held', $unit, $name, "$o " . ($str eq 'true' ? 'string' : 'byte-array') . "/$when/overlap$i", $text . $over . $b, $lines + 1 + ($over =~ tr/\n//),
              "void sweep_probe($c->{params}) /*@ requires $state; @*/ /*@ ensures true; @*/ { /*@ { $open sweep_new($o); assert false; } @*/ }") } } } } }
  }
  next unless $kinds{sites};
  # The functions of the unit: the line of each body's header.
  my @fn; my $depth = 0; my $head = 0;
  while ($blank =~ /([{};])/g) { my $p = pos($blank) - 1; my $x = $1;
    if ($x eq '{') { if ($depth++ == 0) { my $h = substr($blank, $head, $p - $head); if ($h =~ /\b(\w+)\s*\(.*\)\s*$/s && $h !~ /^\s*(?:struct|enum|union|typedef)\b/) { my $at = $head + $-[0]; push @fn, [$p, undef, 1 + (substr($blank, 0, $at) =~ tr/\n//), $1] } else { push @fn, undef } } }
    elsif ($x eq '}') { if (--$depth == 0) { $fn[-1][1] = $p if @fn && defined $fn[-1]; $head = $p + 1 } } elsif ($depth == 0) { $head = $p + 1 } }
  for my $f (grep { defined && defined $_->[1] } @fn) { my ($a, $z, $hline, $caller) = @$f; my $body = substr($blank, $a, $z - $a);
    while ($body =~ /\b(\w+)\(/g) { my $name = $1; my $c = $decl{$name} or next; next if $c->{lemma} || $c->{ens} =~ /(?:^|&\*& )false$/; my $at = $a + $-[1];
      my $st = $at; $st-- while $st > $a && substr($blank, $st - 1, 1) !~ /[;{}]/; my $head = substr($blank, $st, $at - $st); $head =~ s/^\s+//;
      my ($p, $d) = ($at, 0); my $end; my $x;
      for (; $p < $z; $p++) { $x = substr($blank, $p, 1); if ($x eq '(') { $d++ } elsif ($x eq ')') { $d-- } elsif ($x eq '{' || $x eq ';' && $d <= 0) { $end = $p; last } }
      # In a `for (..; ..; ..)`: its opening parenthesis is before $st.
      my $q = $st; $q-- while $q > $a && substr($blank, $q - 1, 1) !~ /[{}]/;
      my $before = substr($blank, $q, $st - $q); my $in_for = ($before =~ tr/(//) > ($before =~ tr/)//);
      my $l = 1 + (substr($blank, 0, $at) =~ tr/\n//); my $place = "$caller:$l"; my $done = 0;
      # Everything is inserted after the call, then the mark before its statement.
      my $first = $st; $first++ while substr($blank, $first, 1) =~ /\s/; my $t = $text;
      my $site = sub { my ($kind, $u) = @_; substr($u, $first, 0) = '/*SWEEP_BEFORE*/'; emit($kind, $unit, $name, $place, $u, $hline) };
      if (!defined $end || $in_for || $head =~ /^(?:for|while|do|else|case|default)\b/ || ($head =~ /^if\b/ && $x eq ';')) { }
      elsif ($x eq '{') { my $cond = substr($blank, $first + 2, $end - $first - 2);
        # `if (F(x)) {`: after the condition, whatever it is; where F is called
        # on some paths only (&&, ||), in the block.
        if ($cond =~ /&&|\|\||\?/) { substr($t, $end + 1, 0) = ' /*@ assert false; @*/' }
        else { substr($t, $first, $end - $first) = 'bool sweep_c = ' . substr($t, $first + 2, $end - $first - 2) . ' ? true : false; /*@ assert false; @*/ if (sweep_c) ' }
        $site->('sites', $t); $done = 1 }
      elsif ($head =~ /^return\b/) { my $sp = $st; $sp++ while substr($blank, $sp, 1) =~ /\s/; my ($type) = (split /\n/, $blank)[$hline - 1] =~ /^\s*([\w \*]*?[ \*]+)\Q$caller\E\s*\(/;
        if (defined $type) { $type =~ s/\b(?:static|inline) //g; my $e = substr($t, $sp + 6, $end - $sp - 6);
          substr($t, $sp, $end - $sp + 1) = "{ $type sweep_r = $e; /*@ assert false; @*/ return sweep_r; }"; $site->('sites', $t); $done = 1 } }
      else { my $k = 0; my ($v) = $head =~ /(?:^|[\s\*])(\w+)\s*=\s*(?:\([\w \*]+\)\s*)?$/; my @as = ('assert false;');
        push @as, "if ($v == 0) { assert false; }", "if ($v != 0) { assert false; }" if defined $v && $c->{ret} !~ /double|float/ && $c->{ens} =~ /\bresult (?:[!=]= 0 )?\?/;
        for my $as (@as) { my $u = $text; substr($u, $end + 1, 0) = " /*@ $as @*/"; $site->($k == 0 ? 'sites' : $k == 1 ? 'sites-null' : 'sites-made', $u); $k++ } $done = 1 }
      if (!$done) { open my $h, '>>', "$out/../unprobed"; print $h "$unit\t$name\t$place\n"; close $h } } }
}
print STDERR join(' ', map { "$_: $count{$_}" } sort keys %count), "\n";
BEGIN { $main::over = <<'G' }
/*@
lemma void sweep_two(uint8 *p) requires uchars(p, ?m, _) &*& uchars(p, ?n, _) &*& 0 < m &*& 0 < n; ensures false; {
  open uchars(p, m, _); open uchars(p, n, _); merge_fractions u_character(p, _); open [2]u_character(p, _); open [2]uchar_(p, _); integer___unique(p); }
lemma void sweep_block(uint8 *p) requires msg_block(p, ?l, ?str) &*& 0 < l &*& external_bytes((uword)p, ?n) &*& 0 < n &*& p == (uint8 *)(uword)p; ensures false; {
  open msg_block(p, l, str); open external_bytes((uword)p, n); sweep_two(p); }
lemma void sweep_bytes(uint8 *p) requires uchars(p, ?l, _) &*& 0 < l &*& external_bytes((uword)p, ?n) &*& 0 < n &*& p == (uint8 *)(uword)p; ensures false; {
  open external_bytes((uword)p, n); sweep_two(p); }
lemma void sweep_header(void *o) requires header(o, _) &*& header(o, _); ensures false; {
  open header(o, _); open header(o, _); pointer_distinct((void **)raw(o) + LAYOUT_HEADER_WORD, (void **)raw(o) + LAYOUT_HEADER_WORD); }
// The control: the word of a new object cannot be that of a heap object.
lemma void sweep_new(void *o) requires header(o, _) &*& pointer_((void **)raw(o), _); ensures false; {
  open header(o, _); pointer__fractions_same_address((void **)raw(o) + LAYOUT_HEADER_WORD, (void **)raw(o)); pointer_distinct((void **)raw(o) + LAYOUT_HEADER_WORD, (void **)raw(o)); }
@*/
G
E
(cd "$work/tree" && perl "$work/gen.pl" "$work/jobs" "$kinds" "$functions" "${units[@]}") || exit 2

verdict_line() {
  local prover out
  # (Z3 refuses some units ("Sort mismatch") and does not end on prims/blit:
  # run.sh verifies those with VeriFast's own prover, too.)
  for prover in "-prover z3v4.5" ""; do
    # shellcheck disable=SC2086
    out="$(cd "$work/tree/$(dirname "$1")" && timeout "$([ -n "$prover" ] && echo 240 || echo 600)" "$VERIFAST" -c -target "$target" -fno-strict-aliasing -assume_left_to_right_evaluation \
      -allow_dead_code $prover -focus "$(basename "$1"):$2" "$(basename "$1")" 2>&1)"
    if grep -m1 'error' <<< "$out"; then return; fi
  done
}
probe() {
  local f line kind unit fn place control out verdict at
  IFS=$'\t' read -r f line kind unit fn place control < "$1"
  out="$(verdict_line "$f" "$line")"
  case "$kind $out" in
    "held "*"0 errors found (0 statements verified)"*) verdict=vacuous ;;
    *"0 errors found"*) verdict=ACCEPTED ;;
    *"Cannot prove false"*|*"Cannot prove condition. (Cannot prove false"*) verdict=refused ;;
    "") verdict=TIMEOUT ;;
    # The overlap lemma (in the lines before the probe) was tried and found
    # no overlap: the call itself went through.
    "held $(basename "$f")("*"No matching heap chunks"*|"held $(basename "$f")("*"Cannot prove"*) verdict=other; at="${out#*\(}"; at="${at%%,*}"
      [ "$at" -lt "$line" ] && [ "$at" -ge "$((line - 13))" ] && verdict=no-overlap ;;
    *) verdict=other ;;
  esac
  # A site that is dead before the call says nothing about the call.
  if [ "$verdict" = ACCEPTED ] && [[ "$kind" = sites* ]]; then
    sed -i 's|/\*SWEEP_BEFORE\*/|/*@ assert false; @*/ |' "$work/tree/$f"
    case "$(verdict_line "$f" "$line")" in *"0 errors found"*) verdict=dead ;; esac
  fi
  # Nor does a state that cannot be: the object in the heap and, by the
  # function's requires, still to be made.
  if [ "$verdict" = ACCEPTED ] && [ "$kind" = held ]; then
    head -n "$((line - 1))" "$work/tree/$f" > "$work/tree/$f.c"
    printf '%s\n' "$control" >> "$work/tree/$f.c"
    case "$(verdict_line "$f.c" "$line")" in *"0 errors found"*) verdict=vacuous ;; esac
    rm -f "$work/tree/$f.c"
  fi
  rm -f "$work/tree/$f"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$verdict" "$kind" "$unit" "$fn" "$place" "$(cut -c1-200 <<< "${out##*error: }")"
}
export -f probe verdict_line
export work target VERIFAST
find "$work/jobs" -type f | sort | xargs -P "$jobs" -I{} bash -c 'probe {}' > "$log.tmp"
sort -t "$(printf '\t')" -k2,2 -k3,3 -k4,4 -k5,5 "$log.tmp" > "$log"; rm -f "$log.tmp"
n="$(find "$work/jobs" -type f | wc -l)"
awk -F'\t' '{ c[$2 " " $1]++ } END { for (k in c) print "  " k ": " c[k] }' "$log" | sort
[ "$(wc -l < "$log")" = "$n" ] || { echo "FAIL  $n probes, $(wc -l < "$log") verdicts"; exit 1; }
# The contracts of ownership no `held` probe could call.
awk -F'\t' '$2 == "held" { all[$4] = 1 } $2 == "held" && ($1 == "no-overlap" || $1 == "ACCEPTED") { ok[$4] = 1 } END { for (f in all) { n++; if (f in ok) k++ } print "  held: " k + 0 " of " n + 0 " functions called in such a state" }' "$log"
if [ -f "$work/unprobed" ]; then
  echo "  call sites not probed (in a loop's or an unbraced statement's head): $(wc -l < "$work/unprobed")"
  sort "$work/unprobed" | sed 's/^/unprobed\tsites\t/' >> "$log"
fi

if [ $selftest = 1 ]; then
  status=0
  want() { if grep -q "$(printf '^ACCEPTED\t%s\t[^\t]*\t%s\t' "$1" "$2")" "$log"; then found=yes; else found=no; fi
    if [ "$found" = "$3" ]; then echo "ok    $1 $2: found: $found"; else echo "FAIL  $1 $2: found: $found"; status=1; fi; }
  want held old_clear yes
  want bare-post old_clear no
  want bare-post bad_post yes
  want sites bad_post yes
  want sites good_post no
  if grep -q "$(printf '^dead\tsites\t[^\t]*\tbad_post\t')" "$log"; then echo "ok    sites bad_post in a dead branch: dead"; else echo "FAIL  sites bad_post in a dead branch"; status=1; fi
  want bare-post good_post no
  # The overlap lemmas themselves (a probe is verified alone).
  { cat "$work/tree/decoder/selftest.gen.c"; sed -n '/^BEGIN { \$main::over/,/^G$/p' "$work/gen.pl" | sed '1d;$d'; } > "$work/tree/decoder/overlaps.c"
  out="$(cd "$work/tree/decoder" && "$VERIFAST" -c -target "$target" -fno-strict-aliasing -assume_left_to_right_evaluation -allow_dead_code -prover z3v4.5 overlaps.c 2>&1 | grep -m1 error)"
  case "$out" in *"0 errors found"*) echo "ok    the overlap lemmas: $out" ;; *) echo "FAIL  the overlap lemmas: $out"; status=1 ;; esac
  exit $status
fi
# Findings: what is accepted, less what is meant.
status=0
while IFS=$'\t' read -r verdict kind unit fn place msg; do
  case "$verdict" in
    TIMEOUT) echo "FAIL  no verdict: $kind $unit $fn $place"; status=1; continue ;;
    ACCEPTED) ;;
    *) continue ;;
  esac
  case "$place" in *"[requires false]"*|*"[ensures false]"*) continue ;; esac
  if awk -F'\t' -v k="$kind" -v u="$unit" -v f="$fn" -v p="${place%%:*}" '!/^#/ && $1 == k && ($2 == u || $2 == "*") && $3 == f && ($4 == p || $4 == "*") { found = 1 } END { exit !found }' contract-sweep.txt; then continue; fi
  echo "FAIL  $kind: $fn in $unit ($place): VeriFast proves false"
  status=1
done < "$log"
[ $status = 0 ] && echo "no contradiction found"
exit $status
