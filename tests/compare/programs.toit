// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Generates random programs.

The programs mix blocks, loops, try-finally, exceptions, and local and
  non-local branches, and trace what they do. The compiler has to keep track
  of the types of the variables through all of that.
*/

VALUES_ ::= ["1", "\"s\"", "3.5", "true", "null"]
TYPES_ ::= ["string", "int", "float", "bool"]
VARIABLES_ ::= ["x", "y"]
METHODS_ ::= 4
MAX-DEPTH_ ::= 8

// The kinds of statements. The ones that are repeated are more likely.
SIMPLE_ ::= [
  "store", "store", "store", "store", "store",
  "trace", "trace", "trace",
  "type-check", "type-check",
  "return", "throw",
]
NESTED_ ::= [
  "if", "if", "try", "try", "try-parameters", "run", "run-try", "stop",
  "catch", "two", "two-fin", "while", "while", "block",
]
IN-LOOP_ ::= ["break", "continue", "continue"]
IN-LABELED-BLOCK_ ::= ["continue-label", "continue-label"]

PRELUDE_ ::= """
  tick_ := 0
  budget_ := 40
  pick:
    rnd_ = (rnd_ * 1103515245 + 12345) & 0x7fffffff
    return (rnd_ >> 16) & 3 != 0
  budget:
    budget_--
    return budget_ > 0
  trace tag v:
    name := v is string ? "s" : v is int ? "i" : v is float ? "f" : v == null ? "n" : v == true ? "t" : v == false ? "F" : "?"
    print "\$tag:\$name"
  run [b]: b.call
  run-try [b]:
    try:
      b.call
    finally:
      tick_++
  stop [b]:
    try:
      b.call
    finally:
      if pick: return
  two [a] [b]:
    try:
      a.call
      b.call
    finally:
      tick_++
  two-fin [a] [b]:
    try:
      a.call
    finally:
      b.call
  """

/**
Returns the source of the program for the given $seed.

The same $seed always gives the same program.
*/
generate seed/int -> string:
  return (Generator_ seed).program

/**
A linear congruential generator, with the constants of drand48.

The random numbers of the core library may change between SDK versions, and
  then a seed would no longer give the same program.
*/
class Random_:
  static MASK_ ::= (1 << 48) - 1
  state_/int := ?

  constructor seed/int:
    state_ = (seed ^ 0x5DEE_CE66D) & MASK_

  /** Returns a number from 0 to $n - 1. */
  next n/int -> int:
    state_ = (state_ * 0x5DEE_CE66D + 0xB) & MASK_
    return (state_ >> 17) % n

  pick list/List -> any:
    return list[next list.size]

class Generator_:
  random_/Random_
  tags_/int := 0
  lines_/List := []

  constructor seed/int:
    random_ = Random_ seed

  program -> string:
    lines_ = ["rnd_ := $(random_.next 1 << 30)", PRELUDE_]
    METHODS_.repeat:
      emit_ 0 "m$it:"
      VARIABLES_.do: | variable | emit_ 1 "$variable/any := $(random_.pick VALUES_)"
      body_ 1 --in-loop=false --labels=[]
      VARIABLES_.do: | variable | emit_ 1 "trace $new-tag_ $variable"
    emit_ 0 "main:"
    METHODS_.repeat:
      emit_ 1 "catch: m$it"
      emit_ 1 "budget_ = 40"
    return (lines_.join "\n") + "\n"

  emit_ depth/int line/string -> none:
    lines_.add ("  " * depth) + line

  new-tag_ -> int:
    return ++tags_

  value_ -> string:
    return random_.pick ((random_.next 100) < 65 ? VALUES_ : VARIABLES_)

  /**
  Adds a few statements.

  The $labels are the names of the calls that the code is in a block for.
  */
  body_ depth/int --in-loop/bool --labels/List -> none:
    count := depth > 2 ? 1 + (random_.next 3) : 2 + (random_.next 4)
    count.repeat: statement_ depth --in-loop=in-loop --labels=labels

  statement_ depth/int --in-loop/bool --labels/List -> none:
    kinds := SIMPLE_
    if depth < MAX-DEPTH_: kinds += NESTED_
    if in-loop: kinds += IN-LOOP_
    if not labels.is-empty: kinds += IN-LABELED-BLOCK_
    kind/string := random_.pick kinds

    if kind == "store":
      emit_ depth "$(random_.pick VARIABLES_) = $value_"
    else if kind == "trace":
      emit_ depth "trace $new-tag_ $(random_.pick VARIABLES_)"
    else if kind == "type-check":
      variable := random_.pick VARIABLES_
      emit_ depth "if $variable is $(random_.pick TYPES_): trace $new-tag_ $variable"
      emit_ depth "else: trace $new-tag_ $variable"
    else if kind == "if":
      emit_ depth "if pick:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "else:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "try":
      emit_ depth "try:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "finally:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "try-parameters":
      emit_ depth "try:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
      emit_ depth "finally: | is-exception exception |"
      emit_ depth + 1 "trace $new-tag_ is-exception"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "run" or kind == "run-try" or kind == "stop":
      emit_ depth "$kind:"
      body_ depth + 1 --in-loop=in-loop --labels=(labels + [kind])
    else if kind == "catch":
      emit_ depth "catch:"
      body_ depth + 1 --in-loop=in-loop --labels=labels
    else if kind == "two" or kind == "two-fin":
      // The blocks are variables, so both of them can have statements.
      a := block-variable_ depth --in-loop=in-loop
      b := block-variable_ depth --in-loop=in-loop
      emit_ depth "$kind $a $b"
    else if kind == "block":
      block := block-variable_ depth --in-loop=in-loop
      emit_ depth "if pick: $(block).call"
      emit_ depth "trace $new-tag_ x"
    else if kind == "while":
      emit_ depth "while budget:"
      body_ depth + 1 --in-loop --labels=labels
    else if kind == "continue-label":
      emit_ depth "if pick: continue.$(random_.pick labels)"
    else if kind == "throw":
      emit_ depth "if pick: throw \"t\""
    else:
      // One of "return", "break", and "continue".
      emit_ depth "if pick: $kind"

  /** Adds a variable that holds a block, and returns its name. */
  block-variable_ depth/int --in-loop/bool -> string:
    name := "block$new-tag_"
    emit_ depth "$name := :"
    body_ depth + 1 --in-loop=in-loop --labels=[]
    return name
